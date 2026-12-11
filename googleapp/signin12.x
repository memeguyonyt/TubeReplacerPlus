// signin12.x
// TubeReplacer - cookie based sign-in for YouTube 12.x.
//
// 12.x replaced GTMOAuth2Authentication / GTMOAuth2SignInInternal with SSOLoginScopedAuthorization and
// SSOOAuth2SignIn. signin.x emulates a web session on the old classes; this does the same for the
// new ones (the hooks only attach when those classes exist).

#include <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <UIKit/UIKit.h>
#import <CommonCrypto/CommonDigest.h>
#import <substrate.h>
#include "appheaders.h"
#include "general.h"
#include "Translators/TRJSONUtils.h"

@interface SSOLoginScopedAuthorization : NSObject
- (NSString *)userEmail; - (void)setUserEmail:(NSString *)v;
- (NSString *)userID; - (void)setUserID:(NSString *)v;
- (void)setCode:(NSString *)v;
- (void)setAccessToken:(NSString *)v;
- (void)setRefreshToken:(NSString *)v;
- (void)setExpirationDate:(NSDate *)v;
- (void)tr_fillAccountInfo:(NSMutableDictionary *)p;
- (void)setParameters:(NSDictionary *)p;
@end

@interface NSObject (TRSignIn12)
- (id)authorization;
- (id)authorizationURL;
- (void)setAuthorizationURL:(NSURL *)u;
- (id)delegate;
- (void)authCodeObtained;
- (void)generateSelectAccountPageWithSID:(NSString *)sid hsid:(NSString *)hsid ssid:(NSString *)ssid sapisid:(NSString *)sapisid;
@end

static NSArray *gTRExtraCookies = nil;
static NSString *TRYouTubeCookieHeader(NSString *sid, NSString *hsid, NSString *ssid, NSString *sapisid);
static NSArray *TRDiscoverAccounts(NSString *cookie, NSString *sapisid);
static NSArray *TRCollectAccountItems(id json);
static NSString *TRSapisidHash(NSString *sapisid, NSString *origin);
static const char kTRParamsKey;
static NSString *const kTRDummy = @"this value shouldn't be seen. if you see this in a request, ping @Preloading with the request sent!";

// UIWebView (<= 13) or WKWebView (14 with enableWebKit); both take loadHTMLString:baseURL:
static id TRSignInWebView(id delegate) {
    @try {
        if ([delegate respondsToSelector:@selector(wkWebView)]) { id w = [delegate performSelector:@selector(wkWebView)]; if (w) return w; }
        if ([delegate respondsToSelector:@selector(webView)]) return [delegate performSelector:@selector(webView)];
        return [delegate valueForKey:@"webView"];
    } @catch (NSException *e) { return nil; }
}

static NSString *TRFormEncode(NSString *s) {
    NSString *r = (NSString *)CFURLCreateStringByAddingPercentEscapes(NULL, (CFStringRef)(s ?: @""), NULL, CFSTR("!*'();:@&=+$,/?%#[]"), kCFStringEncodingUTF8);
    return [r autorelease];
}

// the account fields shared by the cookie jar, the keychain and the request signer
static NSMutableDictionary *TRParams(id auth) {
    NSMutableDictionary *d = objc_getAssociatedObject(auth, &kTRParamsKey);
    if (!d) { d = [NSMutableDictionary dictionary]; objc_setAssociatedObject(auth, &kTRParamsKey, d, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
    return d;
}

// The account's cookie fields are also kept in the app's own plist: after a relaunch the identity comes back from the
// keychain without them on some versions (13.37), and every request then went out anonymous.
static NSString *TRAccountPath(void) { return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Preferences/dev.preloading.tubereplacer.account.plist"]; }
static BOOL TRAccountComplete(NSDictionary *p) {
    for (NSString *k in @[@"SID", @"HSID", @"SSID", @"SAPISID", @"DATASYNC_ID"]) if (![p[k] isKindOfClass:[NSString class]] || ![p[k] length]) return NO;
    return YES;
}
static void TRSaveAccount(NSDictionary *p) {
    if (!TRAccountComplete(p)) return;
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    for (NSString *k in p) if ([p[k] isKindOfClass:[NSString class]]) d[k] = p[k];
    [d writeToFile:TRAccountPath() atomically:YES];
}
static NSDictionary *TRSavedAccount(void) { return [NSDictionary dictionaryWithContentsOfFile:TRAccountPath()]; }

// The web login hands over many more cookies than SID/HSID/SSID/SAPISID. Google now treats a request that carries only those as
// signed out (the library page then answers with a "V…" visitor datasync id), so every signed request carries the complete set.
static NSString *TRCookieHeaderFor(NSDictionary *p) {
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    for (NSString *part in [p[@"COOKIES"] isKindOfClass:[NSString class]] ? [p[@"COOKIES"] componentsSeparatedByString:@"; "] : @[]) {
        NSRange eq = [part rangeOfString:@"="];
        if (eq.location == NSNotFound || eq.location == 0) continue;
        m[[part substringToIndex:eq.location]] = [part substringFromIndex:eq.location + 1];
    }
    NSDictionary *legacy = @{ @"hideBrowserUpgradeBox": @"true", @"HSID": p[@"HSID"] ?: @"", @"SSID": p[@"SSID"] ?: @"", @"SAPISID": p[@"SAPISID"] ?: @"", @"__Secure-3PAPISID": p[@"SAPISID"] ?: @"", @"SID": p[@"SID"] ?: @"", @"SIDCC": p[@"SIDCC"] ?: @"", @"LOGIN_INFO": p[@"LOGIN_INFO"] ?: @"" };
    for (NSString *k in legacy) if ([legacy[k] length] && ![m[k] length]) m[k] = legacy[k];
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *k in m) [parts addObject:[NSString stringWithFormat:@"%@=%@", k, m[k]]];
    return [parts componentsJoinedByString:@"; "];
}
static NSString *TRSHA1Hex(NSString *src) {
    NSData *sd = [src dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t dg[CC_SHA1_DIGEST_LENGTH]; CC_SHA1([sd bytes], (CC_LONG)[sd length], dg);
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", dg[i]];
    return hex;
}
// SAPISIDHASH plus the 1P/3P variants Google's web client sends
static NSString *TRAuthHeaderFor(NSDictionary *p, NSString *prefix, NSString *origin) {
    long now = (long)[[NSDate date] timeIntervalSince1970];
    NSString *cookies = TRCookieHeaderFor(p);
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    for (NSString *part in [cookies componentsSeparatedByString:@"; "]) { NSRange eq = [part rangeOfString:@"="]; if (eq.location != NSNotFound && eq.location > 0) m[[part substringToIndex:eq.location]] = [part substringFromIndex:eq.location + 1]; }
    NSMutableArray *out = [NSMutableArray array];
    NSArray *pairs = @[ @[@"SAPISIDHASH", @"SAPISID"], @[@"SAPISID1PHASH", @"__Secure-1PAPISID"], @[@"SAPISID3PHASH", @"__Secure-3PAPISID"] ];
    for (NSArray *pr in pairs) {
        NSString *v = m[pr[1]]; if (![v length]) continue;
        NSString *src = [prefix length] ? [NSString stringWithFormat:@"%@ %ld %@ %@", prefix, now, v, origin] : [NSString stringWithFormat:@"%ld %@ %@", now, v, origin];
        [out addObject:[NSString stringWithFormat:@"%@ %ld_%@_u", pr[0], now, TRSHA1Hex(src)]];
    }
    return [out componentsJoinedByString:@" "];
}

// a stand-alone authorizer built from the saved copy, for requests made before the app's own identity is ready
id TRSavedAccountAuth(void) {
    static id fallback = nil;
    NSDictionary *saved = TRSavedAccount();
    if (!TRAccountComplete(saved)) return nil;
    Class C = NSClassFromString(@"SSOLoginScopedAuthorization");
    if (!C) return nil;
    if (!fallback) fallback = [[C alloc] init];
    if (![[TRParams(fallback) objectForKey:@"SID"] length]) [TRParams(fallback) addEntriesFromDictionary:saved];
    return fallback;
}

static void TRMarkSignedIn(id auth) {
    NSMutableDictionary *p = TRParams(auth);
    @try {
        [auth setAccessToken:kTRDummy];
        [auth setRefreshToken:kTRDummy];
        [auth setExpirationDate:[NSDate dateWithTimeIntervalSinceNow:100000000]];
        if ([p[@"userEmail"] length]) [auth setUserEmail:p[@"userEmail"]];
        NSString *uid = [p[@"userID"] length] ? p[@"userID"] : p[@"DATASYNC_ID"];
        if ([uid length]) [auth setUserID:uid];
    } @catch (NSException *e) { NSLog(@"[TubeReplacer] signin12: mark failed %@", e); }
}

extern NSDictionary *gTRLastAccountParams;


static NSString *const TRMobileUA = @"Mozilla/5.0 (iPhone; CPU iPhone OS 14_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/14.0 Mobile/15E148 Safari/604.1";
// The Google web login ends on the google.com side; YouTube itself only knows the session after its own sign-in hop
// (accounts.youtube.com SetSID -> youtube.com/signin), which also sets LOGIN_INFO. Run that hop with the login's cookies and
// keep every cookie youtube.com hands back.
static void TRYouTubeSession(NSMutableDictionary *p) {
    @try {
        NSHTTPCookieStorage *jar = [NSHTTPCookieStorage sharedHTTPCookieStorage];
        for (NSHTTPCookie *c in gTRExtraCookies) if ([c isKindOfClass:[NSHTTPCookie class]]) [jar setCookie:c];
        NSMutableDictionary *seen = [NSMutableDictionary dictionary];
        for (NSString *part in [p[@"COOKIES"] length] ? [p[@"COOKIES"] componentsSeparatedByString:@"; "] : @[]) {
            NSRange eq = [part rangeOfString:@"="]; if (eq.location == NSNotFound || eq.location == 0) continue;
            seen[[part substringToIndex:eq.location]] = [part substringFromIndex:eq.location + 1];
        }
        for (NSString *n in @[@"SID", @"HSID", @"SSID", @"SAPISID", @"APISID"]) if ([seen[n] length]) {
            for (NSString *d in @[@".youtube.com", @".google.com"]) {
                NSHTTPCookie *c = [NSHTTPCookie cookieWithProperties:@{ NSHTTPCookieName: n, NSHTTPCookieValue: seen[n], NSHTTPCookieDomain: d, NSHTTPCookiePath: @"/", NSHTTPCookieSecure: @"TRUE" }];
                if (c && ![jar cookiesForURL:[NSURL URLWithString:d.length ? [@"https://www" stringByAppendingString:d] : @"https://www.youtube.com"]].count) [jar setCookie:c];
            }
        }
        NSString *next = @"https%3A%2F%2Fm.youtube.com%2Fsignin%3Faction_handle_signin%3Dtrue%26app%3Dm%26next%3D%252F";
        NSString *u = [NSString stringWithFormat:@"https://accounts.google.com/ServiceLogin?service=youtube&uilel=3&passive=true&hl=en&continue=%@", next];
        NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:u] cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:25];
        [r setValue:TRMobileUA forHTTPHeaderField:@"User-Agent"];
        NSURLResponse *rsp = nil; NSError *err = nil;
        NSData *d = [NSURLConnection sendSynchronousRequest:r returningResponse:&rsp error:&err];
        NSLog(@"[TubeReplacer] signin12: youtube session hop -> %@ http=%ld bytes=%lu err=%@", [[rsp URL] absoluteString], (long)([rsp isKindOfClass:[NSHTTPURLResponse class]] ? [(NSHTTPURLResponse *)rsp statusCode] : 0), (unsigned long)[d length], err);
        NSMutableArray *names = [NSMutableArray array];
        NSMutableDictionary *merged = [NSMutableDictionary dictionaryWithDictionary:seen];
        for (NSString *host in @[@"https://www.youtube.com/", @"https://m.youtube.com/", @"https://accounts.youtube.com/"]) {
            for (NSHTTPCookie *c in [jar cookiesForURL:[NSURL URLWithString:host]]) {
                if (![[c name] length] || ![[c value] length] || [[c name] isEqual:@"tubereplacer_account_selected"]) continue;
                [names addObject:[NSString stringWithFormat:@"%@@%@", [c name], [c domain]]];
                merged[[c name]] = [c value];
            }
        }
        NSLog(@"[TubeReplacer] signin12: youtube cookies after the hop: %@", [names componentsJoinedByString:@","]);
        NSMutableArray *parts = [NSMutableArray array];
        for (NSString *k in merged) [parts addObject:[NSString stringWithFormat:@"%@=%@", k, merged[k]]];
        p[@"COOKIES"] = [parts componentsJoinedByString:@"; "];
    } @catch (NSException *e) { NSLog(@"[TubeReplacer] signin12: youtube session hop failed %@", e); }
}

%hook SSOLoginScopedAuthorization

%new
-(NSMutableDictionary*)parameters { return TRParams(self); }

%new
-(void)setParameters:(NSDictionary*)params {
    NSMutableDictionary *p = TRParams(self);
    [p removeAllObjects];
    if ([params isKindOfClass:[NSDictionary class]]) [p addEntriesFromDictionary:params];
    { NSDictionary *old = gTRLastAccountParams; gTRLastAccountParams = [p copy]; [old release]; }
    TRMarkSignedIn(self);
    TRSaveAccount(p);
}

%new
-(void)setKeysForResponseDictionary:(NSDictionary*)dict {
    [TRParams(self) addEntriesFromDictionary:dict];
    TRMarkSignedIn(self);
}

%new
-(NSString*)sid { return TRParams(self)[@"SID"]; }
%new
-(NSString*)hsid { return TRParams(self)[@"HSID"]; }
%new
-(NSString*)ssid { return TRParams(self)[@"SSID"]; }
%new
-(NSString*)sapisid { return TRParams(self)[@"SAPISID"]; }
%new
-(NSString*)sidcc { return TRParams(self)[@"SIDCC"]; }
%new
-(NSString*)datasyncID { return TRParams(self)[@"DATASYNC_ID"]; }
%new
-(NSString*)channelID { return TRParams(self)[@"CHANNEL_ID"]; }
%new
-(NSString*)pageID { return TRParams(self)[@"PAGE_ID"]; }
%new
-(NSString*)loginInfo { return TRParams(self)[@"LOGIN_INFO"]; }

-(BOOL)canAuthorize {
    NSMutableDictionary *p = TRParams(self);
    if (!TRAccountComplete(p) && [p count]) {   // restored without the cookie fields: fill them from the saved copy
        NSDictionary *saved = TRSavedAccount();
        if (TRAccountComplete(saved)) { for (NSString *k in saved) if (![p[k] length]) p[k] = saved[k]; TRMarkSignedIn(self); }
    }
    return [p[@"SID"] length] && [p[@"HSID"] length] && [p[@"SSID"] length] && [p[@"SAPISID"] length] && [p[@"DATASYNC_ID"] length];
}

-(BOOL)shouldRefreshAccessToken { return NO; }

%new
-(NSString*)persistenceResponseString {
    NSDictionary *p = TRParams(self);
    NSMutableDictionary *data = [NSMutableDictionary dictionary];
    for (NSString *k in @[@"SID", @"HSID", @"SSID", @"SAPISID", @"SIDCC", @"DATASYNC_ID", @"CHANNEL_ID", @"PAGE_ID", @"LOGIN_INFO", @"COOKIES", @"userEmail", @"fullName", @"avatar"])
        if ([p[k] length]) data[k] = p[k];
    if ([p[@"DATASYNC_ID"] length]) data[@"userID"] = p[@"DATASYNC_ID"];
    data[@"refresh_token"] = kTRDummy;
    data[@"refreshToken"] = kTRDummy;   // 14.x restores the identity from the camel-case key and drops the item without it
    if ([p[@"userEmail"] length]) data[@"userEmail"] = p[@"userEmail"];
    data[@"access_token"] = kTRDummy;
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *k in data) [parts addObject:[NSString stringWithFormat:@"%@=%@", TRFormEncode(k), TRFormEncode(data[k])]];
    return [parts componentsJoinedByString:@"&"];
}

%new
-(BOOL)authorizeNSRequest:(NSMutableURLRequest **)request {
    NSMutableDictionary *p = TRParams(self);
    if (!TRAccountComplete(p)) {
        NSMutableArray *missing = [NSMutableArray array];
        for (NSString *k in @[@"SID", @"HSID", @"SSID", @"SAPISID", @"DATASYNC_ID"]) if (![p[k] length]) [missing addObject:k];
        NSDictionary *saved = TRSavedAccount();
        NSLog(@"[TubeReplacer] signin12: account fields missing [%@] (have %lu), %@", [missing componentsJoinedByString:@","], (unsigned long)[p count], TRAccountComplete(saved) ? @"restoring from the saved copy" : @"no saved copy");
        if (TRAccountComplete(saved)) { for (NSString *k in saved) if (![p[k] length]) p[k] = saved[k]; TRMarkSignedIn(self); }
    }
    NSString *sid = p[@"SID"], *hsid = p[@"HSID"], *ssid = p[@"SSID"], *sapisid = p[@"SAPISID"];
    NSString *sidcc = p[@"SIDCC"], *datasyncID = p[@"DATASYNC_ID"], *pageID = p[@"PAGE_ID"], *loginInfo = p[@"LOGIN_INFO"];
    if (![hsid length] || ![ssid length] || ![sapisid length] || ![sid length] || ![datasyncID length] || !*request) return NO;
    [*request setHTTPShouldHandleCookies:NO];
    [*request setValue:TRCookieHeaderFor(p) forHTTPHeaderField:@"Cookie"];
    NSURL *u = [*request URL];
    NSString *toHash = nil;
    for (NSString *c in [datasyncID componentsSeparatedByString:@"||"]) if ([c length]) toHash = c;
    (void)sidcc; (void)loginInfo;
    [*request setValue:TRAuthHeaderFor(p, toHash, [NSString stringWithFormat:@"%@://%@", [u scheme], [u host]]) forHTTPHeaderField:@"Authorization"];
    [*request setValue:[NSString stringWithFormat:@"%@://%@", [u scheme], [u host]] forHTTPHeaderField:@"Origin"];
    if ([pageID length]) {
        [*request setValue:@"0" forHTTPHeaderField:@"X-Goog-AuthUser"];
        [*request setValue:pageID forHTTPHeaderField:@"X-Goog-PageId"];
    }
    return YES;
}

// 13.x: handler-style authorization, handler(error)
-(void)authorizeRequest:(NSMutableURLRequest*)request completionHandler:(void (^)(NSError *))handler {
    NSError *err = nil;
    if (![(id)self authorizeNSRequest:&request])
        err = [NSError errorWithDomain:@"com.google.sso" code:-1001 userInfo:nil];
    if (handler) handler(err);
}

// delegate-style authorization (some callers still use it directly)
-(void)authorizeRequest:(NSMutableURLRequest*)request delegate:(id)delegate didFinishSelector:(SEL)sel {
    NSError *err = nil;
    if (![(id)self authorizeNSRequest:&request])
        err = [NSError errorWithDomain:@"com.google.sso" code:-1001 userInfo:nil];
    if (delegate && sel) ((void (*)(id, SEL, id, id, id))objc_msgSend)(delegate, sel, self, request, err);
}

// "token fetch": the cookies are the credentials, so the only thing left to learn is who the account is
%new
-(void)tr_fillAccountInfo:(NSMutableDictionary*)params {
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://m.youtube.com/getAccountSwitcherEndpoint"]];
    NSString *pageId = params[@"PAGE_ID"];
    [req setValue:TRCookieHeaderFor(params) forHTTPHeaderField:@"Cookie"];
    params[@"userEmail"] = @"invalid@email.address";
    NSURLResponse *rsp = nil; NSError *err = nil;
    NSData *raw = [NSURLConnection sendSynchronousRequest:req returningResponse:&rsp error:&err];
    if (err || ![raw length]) { NSLog(@"[TubeReplacer] signin12: account info failed: %@", err); }
    {   // the mobile switcher is HTML now: when it gave no account details, ask the other sources
        const unsigned char *rb = [raw bytes];
        BOOL jsonish = [raw length] > 5 && (rb[0] == ')' || rb[0] == '{');
        if (!jsonish) {
            NSArray *found = TRDiscoverAccounts(TRYouTubeCookieHeader(params[@"SID"], params[@"HSID"], params[@"SSID"], params[@"SAPISID"]), params[@"SAPISID"]);
            NSDictionary *ai = [found count] ? found[0][@"accountItem"] : nil;
            NSString *em = ai[@"channelHandle"][@"simpleText"], *nm = ai[@"accountName"][@"simpleText"], *ph = ai[@"accountPhoto"][@"thumbnails"][0][@"url"];
            NSLog(@"[TubeReplacer] signin12: account details from the account list: email=%@ name=%@", em, nm);
            if ([em rangeOfString:@"@"].location != NSNotFound) { params[@"userEmail"] = em; params[@"email"] = em; }
            if ([nm length] && ![nm isEqualToString:em]) params[@"fullName"] = nm;
            if ([ph length]) params[@"avatar"] = ph;
            { extern void TRNoteProfile(NSString *, NSString *, NSString *); if ([nm length] && ![nm isEqualToString:em]) TRNoteProfile(nm, nil, ph); }   // name and picture for the account page until the YouTube identity itself is known
            return;
        }
    }
    NSData *clean = raw;
    const unsigned char *b = [raw bytes];
    if ([raw length] >= 5 && b[0] == ')' && b[1] == ']' && b[2] == '}' && b[3] == '\'' && b[4] == '\n') clean = [NSData dataWithBytes:b + 5 length:[raw length] - 5];
    id json = [NSJSONSerialization JSONObjectWithData:clean options:NSJSONReadingMutableContainers error:nil];
    NSDictionary *hdr = [TRJSONUtils dictFromJSON:json keyPath:@"data.actions[0].getMultiPageMenuAction.menu.multiPageMenuRenderer.sections[0].accountSectionListRenderer.header.googleAccountHeaderRenderer"];
    NSString *email = hdr[@"email"][@"simpleText"], *name = hdr[@"name"][@"simpleText"];
    if ([email length]) { params[@"userEmail"] = email; params[@"email"] = email; }
    if ([name length]) params[@"fullName"] = name;
    NSArray *accounts = [TRJSONUtils arrayFromJSON:json keyPath:@"data.actions[0].getMultiPageMenuAction.menu.multiPageMenuRenderer.sections[0].accountSectionListRenderer.contents[0].accountItemSectionRenderer.contents"];
    for (NSDictionary *a in accounts) {
        NSString *ap = [TRJSONUtils stringFromJSON:a keyPath:@"accountItem.serviceEndpoint.selectActiveIdentityEndpoint.supportedTokens[0].pageIdToken"];
        if ((!ap && ![pageId length]) || [ap isEqualToString:pageId]) {
            NSString *photo = [TRJSONUtils stringFromJSON:a keyPath:@"accountItem.accountPhoto.thumbnails[0].url"];
            if (photo) params[@"avatar"] = photo;
            break;
        }
    }
}

-(id)beginTokenFetchWithDelegate:(id)delegate didFinishSelector:(SEL)sel {
    NSLog(@"[TubeReplacer] signin12: token fetch (datasync=%@)", [TRParams(self) objectForKey:@"DATASYNC_ID"]);
    if ([[TRParams(self) objectForKey:@"DATASYNC_ID"] length]) return nil; // already complete: also the refresh path
    SSOLoginScopedAuthorization *me = [(id)self retain];
    id dg = [delegate retain];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        TRYouTubeSession(TRParams(me));
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://m.youtube.com/feed/library?app=mobile"]];
        NSDictionary *p0 = TRParams(me);
        [req setValue:TRCookieHeaderFor(p0) forHTTPHeaderField:@"Cookie"];
        [req setHTTPShouldHandleCookies:NO];
        [req setValue:TRMobileUA forHTTPHeaderField:@"User-Agent"];
        [req setValue:@"https://accounts.google.com/" forHTTPHeaderField:@"Referer"];
        if ([p0[@"PAGE_ID"] length]) { [req setValue:@"0" forHTTPHeaderField:@"X-Goog-AuthUser"]; [req setValue:p0[@"PAGE_ID"] forHTTPHeaderField:@"X-Goog-PageId"]; }
        NSURLResponse *rsp = nil; NSError *err = nil;
        NSData *data = [NSURLConnection sendSynchronousRequest:req returningResponse:&rsp error:&err];
        NSMutableDictionary *params = [NSMutableDictionary dictionaryWithDictionary:TRParams(me)];
        NSString *html = [data length] ? [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease] : nil;
        NSString *datasync = nil, *channel = nil;
        if (html) {
            NSRange r = [html rangeOfString:@"\"datasyncId\":\""];
            if (r.location != NSNotFound) {
                NSUInteger s = r.location + r.length;
                NSRange e = [html rangeOfString:@"\"," options:0 range:NSMakeRange(s, [html length] - s)];
                if (e.location != NSNotFound) datasync = [html substringWithRange:NSMakeRange(s, e.location - s)];
            }
            NSRange endR = [html rangeOfString:@"\\x22,\\x22webPageType\\x22:\\x22WEB_PAGE_TYPE_CHANNEL\\x22" options:NSBackwardsSearch];
            if (endR.location != NSNotFound) {
                NSRange sr = [html rangeOfString:@"\\/channel\\/" options:NSBackwardsSearch range:NSMakeRange(0, endR.location)];
                if (sr.location != NSNotFound) {
                    NSInteger is = sr.location + sr.length, il = endR.location - is;
                    if (il > 0) channel = [[html substringWithRange:NSMakeRange(is, il)] stringByReplacingOccurrencesOfString:@"\\/" withString:@"/"];
                }
            }
            if (!channel) {
                NSRange f = [html rangeOfString:@"\"url\":\"/channel/"];
                if (f.location != NSNotFound) {
                    NSUInteger s = f.location + f.length;
                    NSRange e = [html rangeOfString:@"/videos\"" options:0 range:NSMakeRange(s, [html length] - s)];
                    if (e.location != NSNotFound) channel = [html substringWithRange:NSMakeRange(s, e.location - s)];
                }
            }
        }
        NSLog(@"[TubeReplacer] signin12: library page %lu bytes err=%@ datasync=%@ channel=%@", (unsigned long)[data length], err, datasync, channel);
        NSError *outErr = err;
        if ([datasync length]) {
            params[@"DATASYNC_ID"] = datasync; params[@"userID"] = datasync;
            if ([channel length]) params[@"CHANNEL_ID"] = channel;
            NSLog(@"[TubeReplacer] signin12: reading account details");
            [me tr_fillAccountInfo:params];
            NSLog(@"[TubeReplacer] signin12: account details email=%@ name=%@", params[@"userEmail"], params[@"fullName"]);
            for (NSHTTPCookie *c in [[NSHTTPCookieStorage sharedHTTPCookieStorage] cookiesForURL:[NSURL URLWithString:@"https://www.youtube.com"]])
                if ([c.name isEqualToString:@"SIDCC"]) params[@"SIDCC"] = c.value;
            outErr = nil;
        } else if (!outErr) {
            outErr = [NSError errorWithDomain:@"com.google.sso" code:-1002 userInfo:@{ NSLocalizedDescriptionKey: @"Could not read the account." }];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            NSLog(@"[TubeReplacer] signin12: token fetch done err=%@, calling the sign-in delegate", outErr);
            if (!outErr) [me setParameters:params];
            if (dg && sel) ((void (*)(id, SEL, id, id, id))objc_msgSend)(dg, sel, me, nil, outErr);
            [dg release]; [me release];
        });
    });
    return nil;
}

%end

static BOOL TRProcessSignInCookies(id signIn, id cookieStorage, NSArray *extra) {
    NSURL *url = [NSURL URLWithString:@"https://m.youtube.com/ytscframe"];
    NSArray *cookies = [cookieStorage cookiesForURL:url];
    if ([extra count]) {   // 14.x WebKit sign-in: the cookies come from WKWebView, not the shared jar
        { NSArray *old = gTRExtraCookies; gTRExtraCookies = [extra copy]; [old release]; }
        NSMutableDictionary *byName = [NSMutableDictionary dictionary];
        for (NSHTTPCookie *c in cookies) byName[[c name]] = c;
        for (NSHTTPCookie *c in extra) {
            if (![c isKindOfClass:[NSHTTPCookie class]]) continue;
            NSString *d = [c domain] ?: @"";
            if ([d rangeOfString:@"youtube"].location == NSNotFound && [d rangeOfString:@"google"].location == NSNotFound) continue;
            byName[[c name]] = c;
        }
        cookies = [byName allValues];
    }
    NSHTTPCookie *sid = nil, *hsid = nil, *ssid = nil, *sapisid = nil, *sidcc = nil, *logininfo = nil, *pageid = nil;
    for (NSHTTPCookie *c in cookies) {
        NSString *n = [c name];
        if ([n isEqual:@"SID"]) sid = c;
        else if ([n isEqual:@"HSID"]) hsid = c;
        else if ([n isEqual:@"SSID"]) ssid = c;
        else if ([n isEqual:@"SAPISID"] || [n isEqual:@"__Secure-3PAPISID"]) sapisid = c;
        else if ([n isEqual:@"SIDCC"]) sidcc = c;
        else if ([n isEqual:@"LOGIN_INFO"]) logininfo = c;
        else if ([n isEqual:@"tubereplacer_account_selected"]) pageid = c;
    }
    {
        NSMutableArray *names = [NSMutableArray array];
        for (NSHTTPCookie *c in cookies) [names addObject:[c name]];
        NSLog(@"[TubeReplacer] signin12: cookiesChanged: %lu cookies for ytscframe [%@] SID=%d HSID=%d SSID=%d SAPISID=%d selected=%d",
              (unsigned long)[cookies count], [names componentsJoinedByString:@","], sid != nil, hsid != nil, ssid != nil, sapisid != nil, pageid != nil);
    }
    if (!(sid && hsid && ssid && sapisid)) return NO;
    if (!pageid) {
        id webView = TRSignInWebView([signIn delegate]);
        NSURL *curURL = [webView respondsToSelector:@selector(request)] ? [[webView request] URL] : ([webView respondsToSelector:@selector(URL)] ? [webView URL] : nil);
        if (![[curURL absoluteString] isEqualToString:@"https://m.youtube.com/ytscframe?tubereplacer_next_login=1"]) {
            NSLog(@"[TubeReplacer] signin12: cookies ready, showing the account selector");
            [webView loadHTMLString:@"Loading..." baseURL:[NSURL URLWithString:@"https://m.youtube.com/ytscframe?tubereplacer_next_login=1"]];
            [signIn generateSelectAccountPageWithSID:[sid value] hsid:[hsid value] ssid:[ssid value] sapisid:[sapisid value]];
        }
        return NO;
    }
    NSString *pageValue = [pageid value];
    if ([pageValue isEqualToString:@"None"]) pageValue = nil;
    NSMutableDictionary *code = [@{ @"SID": [sid value], @"HSID": [hsid value], @"SSID": [ssid value], @"SAPISID": [sapisid value] } mutableCopy];
    if (pageValue) code[@"PAGE_ID"] = pageValue;
    if ([logininfo value]) code[@"LOGIN_INFO"] = [logininfo value];
    if ([sidcc value]) code[@"SIDCC"] = [sidcc value];
    {   // keep every cookie of the web login (the 1P/3P session cookies are what Google checks now)
        NSMutableArray *parts = [NSMutableArray array];
        for (NSHTTPCookie *c in cookies) {
            NSString *n = [c name], *v = [c value];
            if (![n length] || ![v length] || [n isEqual:@"tubereplacer_account_selected"] || [n rangeOfString:@"; "].location != NSNotFound) continue;
            [parts addObject:[NSString stringWithFormat:@"%@=%@", n, v]];
        }
        if ([parts count]) code[@"COOKIES"] = [parts componentsJoinedByString:@"; "];
    }
    NSLog(@"[TubeReplacer] signin12: account chosen (page %@)", pageValue ?: @"main");
    id auth = [signIn authorization];
    [auth setKeysForResponseDictionary:code];
    [code release];
    [signIn authCodeObtained];
    [cookieStorage deleteCookie:sid];
    return YES;
}

// ---- the "Choose an account" page: robust account discovery ----
static BOOL gTRSelFallback = NO;
// 14.x / newer Music: the sign-in runs in a WKWebView, whose cookies are not in the shared jar; they are handed over as an array
// who is signed in on this browser session: account items in the shape of the account switcher's (name, email as the byline, picture).
// Google's mobile switcher page is HTML now, so ask the places that still answer: the account list, the desktop switcher, the web accounts_list.
static NSDictionary *TRAccountItem(NSString *name, NSString *email, NSString *pic, NSString *pageId) {
    NSMutableDictionary *it = [NSMutableDictionary dictionaryWithDictionary:@{ @"accountName": @{ @"simpleText": name.length ? name : (email.length ? email : @"YouTube account") },
        @"accountPhoto": @{ @"thumbnails": @[ @{ @"url": pic ?: @"" } ] }, @"channelHandle": @{ @"simpleText": email ?: @"" } }];
    if ([pageId length]) it[@"serviceEndpoint"] = @{ @"selectActiveIdentityEndpoint": @{ @"supportedTokens": @[ @{ @"pageIdToken": @{ @"pageId": pageId } } ] } };
    return @{ @"accountItem": it };
}
static NSData *TRFetch(NSMutableURLRequest *r, NSString *cookie) {
    [r setHTTPShouldHandleCookies:NO];
    [r setTimeoutInterval:8];
    [r setValue:cookie forHTTPHeaderField:@"Cookie"];
    return [NSURLConnection sendSynchronousRequest:r returningResponse:nil error:nil];
}
// ListAccounts answers with a small HTML page whose JSON is written as a JavaScript string (\x22 for quotes, \x5b ...): undo that
static NSString *TRUnescapeJS(NSString *t) {
    if ([t rangeOfString:@"\\"].location == NSNotFound) return t;
    NSMutableString *o = [NSMutableString stringWithCapacity:[t length]];
    NSUInteger i = 0, n = [t length];
    while (i < n) {
        unichar c = [t characterAtIndex:i];
        if (c == '\\' && i + 1 < n) {
            unichar e = [t characterAtIndex:i + 1];
            if ((e == 'x' && i + 3 < n) || (e == 'u' && i + 5 < n)) {
                NSUInteger len = e == 'x' ? 2 : 4;
                unsigned v = 0;
                if ([[NSScanner scannerWithString:[t substringWithRange:NSMakeRange(i + 2, len)]] scanHexInt:&v]) { [o appendFormat:@"%C", (unichar)v]; i += 2 + len; continue; }
            }
            [o appendFormat:@"%C", e]; i += 2; continue;   // \/ \" \\ \'
        }
        [o appendFormat:@"%C", c]; i++;
    }
    return o;
}
// the ["gaia.l.a.r",[...]] array out of whatever wraps it
static id TRParseListAccounts(NSData *d) {
    if (![d length]) return nil;
    id j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    if (j) return j;
    NSString *t = [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] autorelease];
    t = TRUnescapeJS(t);
    NSRange r = [t rangeOfString:@"[\"gaia.l.a.r\""];
    if (r.location == NSNotFound) return nil;
    int depth = 0; BOOL str = NO; NSUInteger i = r.location;
    for (; i < [t length]; i++) {
        unichar c = [t characterAtIndex:i];
        if (str) { if (c == '\\') i++; else if (c == '"') str = NO; continue; }
        if (c == '"') str = YES; else if (c == '[') depth++; else if (c == ']' && --depth == 0) { i++; break; }
    }
    if (depth != 0) return nil;
    return [NSJSONSerialization JSONObjectWithData:[[t substringWithRange:NSMakeRange(r.location, i - r.location)] dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
}
static NSString *TRFirstEmail(NSData *d) {
    NSString *t = [d length] ? [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] autorelease] : nil;
    if (!t) return nil;
    t = TRUnescapeJS(t);
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\\.[A-Za-z0-9-]+)*\\.[A-Za-z]{2,}" options:0 error:nil];
    for (NSTextCheckingResult *m in [re matchesInString:t options:0 range:NSMakeRange(0, MIN((NSUInteger)[t length], (NSUInteger)2000000))]) {
        NSString *e = [t substringWithRange:m.range];
        if ([e hasSuffix:@"youtube.com"] || [e hasSuffix:@"google.com"] || [e hasSuffix:@"gstatic.com"] || [e hasSuffix:@".png"] || [e hasSuffix:@".js"]) continue;
        return e;
    }
    return nil;
}
static NSArray *TRDiscoverAccounts(NSString *cookie, NSString *sapisid) {
    NSMutableArray *out = [NSMutableArray array];
    // 1: the account list
    for (NSString *u in @[ @"https://accounts.google.com/ListAccounts?gpsia=1&source=ChromiumBrowser&json=standard", @"https://accounts.google.com/ListAccounts?json=standard&source=YouTube&origin=https%3A%2F%2Fwww.youtube.com" ]) {
        NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:u]];
        [r setValue:@"https://www.youtube.com" forHTTPHeaderField:@"Origin"];
        NSData *d = TRFetch(r, cookie);
        id j = TRParseListAccounts(d);
        if ([j isKindOfClass:[NSArray class]] && [j count] > 1 && [j[1] isKindOfClass:[NSArray class]])
            for (id a in j[1]) {
                if (![a isKindOfClass:[NSArray class]] || [a count] < 4) continue;
                NSString *pic = ([a count] > 4 && [a[4] isKindOfClass:[NSString class]]) ? a[4] : @"";
                if ([pic hasPrefix:@"//"]) pic = [@"https:" stringByAppendingString:pic];
                [out addObject:TRAccountItem([a[2] description], [a[3] description], pic, nil)];
            }
        NSLog(@"[TubeReplacer] signin12: ListAccounts -> %lu byte(s), %lu account(s)", (unsigned long)[d length], (unsigned long)[out count]);
        if ([out count]) return out;
        NSString *em = TRFirstEmail(d);
        if (em && [d length] < 20000) { [out addObject:TRAccountItem(nil, em, nil, nil)]; return out; }
    }
    // 2: the desktop switcher
    {
        NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://www.youtube.com/getAccountSwitcherEndpoint"]];
        [r setValue:@"https://www.youtube.com" forHTTPHeaderField:@"Origin"];
        [r setValue:@"1" forHTTPHeaderField:@"X-YouTube-Client-Name"];
        [r setValue:@"2.20241001.00.00" forHTTPHeaderField:@"X-YouTube-Client-Version"];
        [r setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15" forHTTPHeaderField:@"User-Agent"];
        if ([sapisid length]) [r setValue:TRSapisidHash(sapisid, @"https://www.youtube.com") forHTTPHeaderField:@"Authorization"];
        NSData *d = TRFetch(r, cookie);
        const unsigned char *b = [d bytes]; NSUInteger skip = ([d length] > 5 && b[0] == ')') ? 5 : 0;
        id j = [d length] > skip ? [NSJSONSerialization JSONObjectWithData:[d subdataWithRange:NSMakeRange(skip, [d length] - skip)] options:0 error:nil] : nil;
        NSArray *items = j ? TRCollectAccountItems(j) : nil;
        NSLog(@"[TubeReplacer] signin12: desktop switcher -> %lu byte(s), %lu item(s)", (unsigned long)[d length], (unsigned long)[items count]);
        for (NSDictionary *it in items) {
            NSDictionary *ai = it[@"accountItem"];
            NSString *by = ai[@"accountByline"][@"simpleText"] ?: ai[@"channelHandle"][@"simpleText"] ?: @"";
            NSString *pic = ai[@"accountPhoto"][@"thumbnails"][0][@"url"];
            NSString *page = ai[@"serviceEndpoint"][@"selectActiveIdentityEndpoint"][@"supportedTokens"][0][@"pageIdToken"][@"pageId"];
            [out addObject:TRAccountItem(ai[@"accountName"][@"simpleText"], by, pic, page)];
        }
        if ([out count]) return out;
        NSString *em = TRFirstEmail(d);
        if (em && [d length] < 200000) { [out addObject:TRAccountItem(nil, em, nil, nil)]; return out; }
    }
    return out;
}
static void TRCollectAccountItemsInto(id n, NSMutableArray *out, int depth) {
    if (depth > 24) return;
    if ([n isKindOfClass:[NSDictionary class]]) {
        if ([n[@"accountItem"] isKindOfClass:[NSDictionary class]]) { [out addObject:n]; return; }
        for (id k in n) TRCollectAccountItemsInto(n[k], out, depth + 1);
    } else if ([n isKindOfClass:[NSArray class]]) { for (id e in n) TRCollectAccountItemsInto(e, out, depth + 1); }
}
static NSArray *TRCollectAccountItems(id json) { NSMutableArray *a = [NSMutableArray array]; TRCollectAccountItemsInto(json, a, 0); return a; }
static NSString *TRYouTubeCookieHeader(NSString *sid, NSString *hsid, NSString *ssid, NSString *sapisid) {
    NSMutableDictionary *m = [NSMutableDictionary dictionaryWithObjectsAndKeys:@"true", @"hideBrowserUpgradeBox", hsid ?: @"", @"HSID", ssid ?: @"", @"SSID", sapisid ?: @"", @"SAPISID", sapisid ?: @"", @"__Secure-3PAPISID", sid ?: @"", @"SID", nil];
    for (NSString *u in @[ @"https://m.youtube.com/ytscframe", @"https://www.youtube.com/", @"https://accounts.google.com/" ]) {
        for (NSHTTPCookie *c in [[NSHTTPCookieStorage sharedHTTPCookieStorage] cookiesForURL:[NSURL URLWithString:u]]) {
            NSString *n = [c name]; NSString *v = [c value];
            if ([n length] && [v length] && ![n isEqual:@"tubereplacer_account_selected"] && !m[n]) m[n] = v;
        }
    }
    for (NSHTTPCookie *c in gTRExtraCookies) {
        NSString *n = [c name], *v = [c value], *d = [c domain] ?: @"";
        if (![n length] || ![v length] || [n isEqual:@"tubereplacer_account_selected"]) continue;
        if ([d rangeOfString:@"youtube"].location == NSNotFound && [d rangeOfString:@"google"].location == NSNotFound) continue;
        if (!m[n]) m[n] = v;
    }
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *k in m) [parts addObject:[NSString stringWithFormat:@"%@=%@", k, m[k]]];
    return [parts componentsJoinedByString:@"; "];
}
static NSString *TRSapisidHash(NSString *sapisid, NSString *origin) {
    long now = (long)[[NSDate date] timeIntervalSince1970];
    NSData *sd = [[NSString stringWithFormat:@"%ld %@ %@", now, sapisid, origin] dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t dg[CC_SHA1_DIGEST_LENGTH]; CC_SHA1([sd bytes], (CC_LONG)[sd length], dg);
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", dg[i]];
    return [NSString stringWithFormat:@"SAPISIDHASH %ld_%@", now, hex];
}

%hook SSOOAuth2SignIn

%new
-(void)generateSelectAccountPageWithSID:(NSString*)sid hsid:(NSString*)hsid ssid:(NSString*)ssid sapisid:(NSString*)sapisid {
  NSMutableURLRequest *request;
  if (gTRSelFallback) { // the mobile switcher page gave no accounts: ask the web accounts list instead
    NSString *origin = @"https://www.youtube.com";
    request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/account/accounts_list?prettyPrint=false&key=AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8"]];
    [request setHTTPMethod:@"POST"];
    [request setHTTPBody:[NSJSONSerialization dataWithJSONObject:@{ @"context": @{ @"client": @{ @"clientName": @"WEB", @"clientVersion": @"2.20241001.00.00", @"hl": @"en" } } } options:0 error:nil]];
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [request setValue:origin forHTTPHeaderField:@"Origin"];
    [request setValue:origin forHTTPHeaderField:@"X-Origin"];
    [request setValue:TRSapisidHash(sapisid, origin) forHTTPHeaderField:@"Authorization"];
    [request setValue:@"0" forHTTPHeaderField:@"X-Goog-AuthUser"];
  } else {
    request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://m.youtube.com/getAccountSwitcherEndpoint"]];
    [request setValue:TRSapisidHash(sapisid, @"https://m.youtube.com") forHTTPHeaderField:@"Authorization"];
    [request setValue:@"https://m.youtube.com" forHTTPHeaderField:@"Origin"];
  }
  [request setHTTPShouldHandleCookies:NO];
  [request setValue:TRYouTubeCookieHeader(sid, hsid, ssid, sapisid) forHTTPHeaderField:@"Cookie"];

  [NSURLConnection sendAsynchronousRequest:request 
                                      queue:[NSOperationQueue mainQueue] 
                          completionHandler:^(NSURLResponse *response, NSData *data, NSError *error) {
      NSString *htmlString = @"";
      if (error) {
          htmlString = [NSString stringWithFormat:@"<html><body>Something went wrong. %@", error];
          NSLog(@"Error: %@", error.localizedDescription);
      } else {
          const char *rawBytes = (const char *)[data bytes]; NSUInteger skip = ([data length] > 5 && rawBytes[0] == ')') ? 5 : 0;
          NSData *cleanData = [NSData dataWithBytes:rawBytes + skip length:[data length] - skip];
          NSDictionary *json = [NSJSONSerialization JSONObjectWithData:cleanData options:NSJSONReadingMutableContainers error:nil];

          NSArray *accounts = [TRJSONUtils arrayFromJSON:json keyPath:@"data.actions[0].getMultiPageMenuAction.menu.multiPageMenuRenderer.sections[0].accountSectionListRenderer.contents[0].accountItemSectionRenderer.contents"];

          NSArray *generic = TRCollectAccountItems(json);
          NSLog(@"[TubeReplacer] signin12: account switcher%@ http=%ld bytes=%lu path=%lu generic=%lu keys=%@", gTRSelFallback ? @" (accounts_list)" : @"", (long)([response isKindOfClass:[NSHTTPURLResponse class]] ? [(NSHTTPURLResponse *)response statusCode] : 0), (unsigned long)[data length], (unsigned long)[accounts count], (unsigned long)[generic count], [json isKindOfClass:[NSDictionary class]] ? [[json allKeys] componentsJoinedByString:@","] : @"(not json)");
          if (![accounts count]) accounts = generic;
          if (![accounts count] && !gTRSelFallback) { gTRSelFallback = YES; [self generateSelectAccountPageWithSID:sid hsid:hsid ssid:ssid sapisid:sapisid]; return; }
          gTRSelFallback = NO;
          if (![accounts count]) {
              NSLog(@"[TubeReplacer] signin12: account switcher gave nothing (%@), asking Google's account list", [[[NSString alloc] initWithData:[data length] > 400 ? [data subdataWithRange:NSMakeRange(0, 400)] : data encoding:NSUTF8StringEncoding] autorelease]);
              accounts = TRDiscoverAccounts(TRYouTubeCookieHeader(sid, hsid, ssid, sapisid), sapisid);
              if (![accounts count]) accounts = @[ @{ @"accountItem": @{ @"accountName": @{ @"simpleText": @"Continue with this account" }, @"accountPhoto": @{ @"thumbnails": @[ @{ @"url": @"" } ] }, @"channelHandle": @{ @"simpleText": @"" } } } ];
          }
          // int index = -1;
          
          NSMutableString *allAccountsHTML = [[NSMutableString alloc] init];
          for (NSDictionary *account in accounts) {
              if (![TRJSONUtils stringFromJSON:account keyPath:@"accountItem.accountName.simpleText"]) continue;
              NSLog(@"account -> %@", account);
              // index++;

              NSString *pageId = [TRJSONUtils stringFromJSON:account keyPath:@"accountItem.serviceEndpoint.selectActiveIdentityEndpoint.supportedTokens[0].pageIdToken.pageId"];
              if (!pageId) {
                pageId = @"None";
              }

              NSString *accountElement = [NSString stringWithFormat:@"<li class=\"active-session-account\">"
                                  "<button onclick=\"javascript:selectAccount('%@')\">"
                                  "<img class=\"account-image\" alt=\"\" src=\"%@\">" // photo
                                  "<span class=\"account-name\">%@</span>" // name
                                  "<span class=\"account-email\">%@</span>" // handle
                                  "</button>"
                                  "</li>", 
                                  pageId,
                                  [TRJSONUtils stringFromJSON:account keyPath:@"accountItem.accountPhoto.thumbnails[0].url"],
                                  [TRJSONUtils stringFromJSON:account keyPath:@"accountItem.accountName.simpleText"],
                                  [TRJSONUtils stringFromJSON:account keyPath:@"accountItem.channelHandle.simpleText"]
              ];

              [allAccountsHTML appendString:accountElement];
          }
          NSError *err = nil;
          NSString *baseHTML = [NSString stringWithContentsOfFile:@"/Library/Application Support/TubeReplacer/account_selector.html" encoding:NSUTF8StringEncoding error:&err];
          htmlString = [baseHTML stringByReplacingOccurrencesOfString:@"{{ SPECIAL_TUBEREPLACER_ACCOUNTS_FIELD }}" withString:allAccountsHTML];


          htmlString = [htmlString stringByReplacingOccurrencesOfString:@"{{ SPECIAL_TUBEREPLACER_SIDCC_FIELD }}" withString:allAccountsHTML]; // hack!
        }

        // gets rid of some... problematic cookies for setting profile.
        NSHTTPCookieStorage *browserCookies = [NSHTTPCookieStorage sharedHTTPCookieStorage];
        NSArray<NSHTTPCookie*> *urlCookies = [browserCookies cookiesForURL:[NSURL URLWithString:@"https://m.youtube.com/ytscframe"]];

        for (NSHTTPCookie* cookie in urlCookies) {
            NSString *cookieName = [cookie name];
            if ([cookieName isEqual:@"SID"]) {
                continue;
            }
            if ([cookieName isEqual:@"HSID"]) {
                continue;
            }
            if ([cookieName isEqual:@"SSID"]) {
                continue;
            }
            if ([cookieName isEqual:@"SAPISID"]) {
                continue;
            }
            if ([cookieName isEqual:@"SIDCC"]) {
                continue;
            }
            if ([cookieName isEqual:@"__Secure-3PAPISID"]) { // same value as sapisid
                continue;
            }
            if ([cookieName isEqual:@"tubereplacer_account_selected"]) {
                continue;
            }
            if ([cookieName isEqual:@"LOGIN_INFO"]) {
                continue;
            }
            [browserCookies deleteCookie:cookie];
        }

        // render
        id webView = TRSignInWebView([(id)self delegate]);
        [webView loadHTMLString:htmlString baseURL:[NSURL URLWithString:@"https://m.youtube.com/ytscframe?tubereplacer_next_login=1"]];
  }];

  


}

-(BOOL)cookiesChanged:(id)cookieStorage {
    return TRProcessSignInCookies(self, cookieStorage, nil);
}

// 13.x: the sign-in screen hands over the cookie array and looks for an oauth_code cookie itself
-(void)cookiesDidUpdate:(id)cookies {
    TRProcessSignInCookies(self, [NSHTTPCookieStorage sharedHTTPCookieStorage], [cookies isKindOfClass:[NSArray class]] ? cookies : nil);
}

-(void)authCodeObtained {
    if ([[self valueForKey:@"_hasHandledCallback"] boolValue]) return;
    [self setValue:@YES forKey:@"_hasHandledCallback"];
    NSLog(@"[TubeReplacer] signin12: fetching account details");
    ((id (*)(id, SEL, id, SEL))objc_msgSend)([(id)self authorization], NSSelectorFromString(@"beginTokenFetchWithDelegate:didFinishSelector:"), self, NSSelectorFromString(@"auth:finishedWithFetcher:error:"));
}

-(void)auth:(id)a finishedWithFetcher:(id)f error:(NSError*)e {
    NSLog(@"[TubeReplacer] signin12: auth:finishedWithFetcher err=%@", e);
    %orig;
    NSLog(@"[TubeReplacer] signin12: auth:finishedWithFetcher returned");
}

-(void)invokeFinalCallbackWithError:(NSError*)e {
    NSLog(@"[TubeReplacer] signin12: final callback err=%@ delegate=%@", e, [(id)self delegate]);
    %orig;
    NSLog(@"[TubeReplacer] signin12: final callback returned");
}

-(void)startSigningIn {
    // 12.x's auth advice has no URL we can set (it is built from the dead server's answer), so the
    // sign-in is pointed at the YouTube web login here
    NSLog(@"[TubeReplacer] signin12: start signing in (advice url: %@)", [(id)self authorizationURL]);
    [(id)self setAuthorizationURL:[NSURL URLWithString:@"https://accounts.google.com/ServiceLogin?service=youtube&uilel=3&passive=true&continue=https://m.youtube.com/ytscframe&app=m&hl=en&next=%2F&hl=en&flowName=WebLiteSignIn"]];
    %orig;
}

%end

%hook SSOSignInViewController

-(BOOL)webView:(UIWebView*)wv shouldStartLoadWithRequest:(NSURLRequest*)req navigationType:(int)t {
    NSLog(@"[TubeReplacer] signin12: web load %@", [[req URL] absoluteString]);
    return %orig;
}
-(void)webViewDidFinishLoad:(UIWebView*)wv {
    NSLog(@"[TubeReplacer] signin12: web finished %@", [[[wv request] URL] absoluteString]);
    %orig;
}
-(void)webView:(UIWebView*)wv didFailLoadWithError:(NSError*)e {
    NSLog(@"[TubeReplacer] signin12: web failed %@", e);
    %orig;
}

// start every sign-in from a clean browser, like GTMOAuth2ViewControllerTouch does in signin.x
-(void)viewWillAppear:(BOOL)animated {
    NSHTTPCookieStorage *storage = [NSHTTPCookieStorage sharedHTTPCookieStorage];
    for (NSString *u in @[@"https://m.youtube.com/", @"https://accounts.youtube.com/", @"https://accounts.google.com/"])
        for (NSHTTPCookie *c in [[storage cookiesForURL:[NSURL URLWithString:u]] copy]) [storage deleteCookie:c];
    NSLog(@"[TubeReplacer] signin12: sign-in screen");
    %orig;
}

%end

%hook SSOSignInViewController
-(void)signIn:(id)si finishedWithAuth:(id)a error:(NSError*)e {
    NSLog(@"[TubeReplacer] signin12: view controller signIn:finishedWithAuth err=%@", e);
    %orig;
    NSLog(@"[TubeReplacer] signin12: view controller signIn:finishedWithAuth returned");
}
%end

%hook SSOService
-(BOOL)writeAndAuthorizeIdentity:(id)ident outputIdentity:(id*)out error:(NSError**)err {
    NSLog(@"[TubeReplacer] signin12: writeAndAuthorizeIdentity %@", ident);
    BOOL r = %orig;
    NSLog(@"[TubeReplacer] signin12: writeAndAuthorizeIdentity -> %d err=%@", r, err ? *err : nil);
    return r;
}
-(BOOL)updateKeychainForIdentity:(id)ident error:(NSError**)err {
    BOOL r = %orig;
    NSLog(@"[TubeReplacer] signin12: updateKeychain -> %d err=%@", r, err ? *err : nil);
    return r;
}
-(void)markIdentityAsSelected:(id)ident {
    NSLog(@"[TubeReplacer] signin12: markIdentityAsSelected");
    %orig;
}
-(void)postIdentityListChangedNotificationWithUserInfo:(id)ui {
    NSLog(@"[TubeReplacer] signin12: identity list changed");
    %orig;
}
%end

%hook SSOIdentityPrivate
-(void)signIn:(id)si finishedWithAuth:(id)a error:(NSError*)e {
    NSLog(@"[TubeReplacer] signin12: identity signIn:finishedWithAuth err=%@ email=%@", e, [a respondsToSelector:@selector(userEmail)] ? [a userEmail] : nil);
    %orig;
    NSLog(@"[TubeReplacer] signin12: identity signIn:finishedWithAuth returned");
}
-(void)requestTokenForScopes:(id)sc clientID:(id)cid extraParameters:(id)ex callback:(id)cb callbackQueue:(id)q {
    NSLog(@"[TubeReplacer] signin12: identity requestTokenForScopes %@ client=%@", sc, cid);
    %orig;
}
-(void)requestTokenForService:(id)svc callback:(id)cb {
    NSLog(@"[TubeReplacer] signin12: identity requestTokenForService %@", svc);
    %orig;
}
-(void)writeLibraryAccessToken {
    NSLog(@"[TubeReplacer] signin12: writeLibraryAccessToken");
    %orig;
    NSLog(@"[TubeReplacer] signin12: writeLibraryAccessToken returned");
}
%end

static BOOL gTRSignInURLStarted = NO; static NSTimeInterval gTRSignInURLStartedAt = 0;
static NSURL *TRWebLoginURL(void) { return [NSURL URLWithString:@"https://accounts.google.com/ServiceLogin?service=youtube&uilel=3&passive=true&continue=https://m.youtube.com/ytscframe&app=m&hl=en&next=%2F&hl=en&flowName=WebLiteSignIn"]; }
@interface NSObject (TRIface)
- (id)signInContext;
- (id)signInCallback;
@end

%hook SSOInterfaceController
-(void)service:(id)svc willBeginSignInWithCallback:(id)cb {
    NSLog(@"[TubeReplacer] signin12: willBeginSignIn callback=%@ context=%@", cb, [(id)self signInContext]);
    %orig;
    NSLog(@"[TubeReplacer] signin12: willBeginSignIn done; context callback=%@", [[(id)self signInContext] signInCallback]);
}
-(void)service:(id)svc startSignInWithAuthAdvice:(id)advice callback:(id)cb {
    gTRSignInURLStarted = YES;
    NSLog(@"[TubeReplacer] signin12: startSignInWithAuthAdvice(callback) code=%@ uri=%@", [advice valueForKey:@"adviceCode"], [advice valueForKey:@"URI"]);
    %orig;
}
-(void)service:(id)svc startSignInWithAuthAdvice:(id)advice {
    gTRSignInURLStarted = YES;
    NSLog(@"[TubeReplacer] signin12: startSignInWithAuthAdvice context=%@ callback=%@ code=%@", [(id)self signInContext], [[(id)self signInContext] signInCallback], [advice valueForKey:@"adviceCode"]);
    %orig;
}
-(id)signInViewControllerWithService:(id)svc completionHandler:(id)h {
    NSLog(@"[TubeReplacer] signin12: creating sign-in view controller handler=%@", h);
    id vc = %orig;
    // YouTube Music 1.10: the page only starts loading once the service hands the interface a sign-in URL
    // (service:startSignInWithURL:), which needs an answer from the dead sign-in server: nothing ever loads (white screen).
    // If no URL has come shortly after the screen is made, start it with the YouTube web login ourselves.
    SEL st = @selector(service:startSignInWithURL:);
    if ([self respondsToSelector:st] && [[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.google.ios.youtubemusic"]) {
        // the service may already have handed over the URL a moment ago (it does so before the screen is made): only start
        // the web login when nothing started in the last few seconds, a second start reloads the page under the person
        // (2.0.569 skipped it when the service had started a moment earlier, but that start comes before this screen exists and
        // loads nothing: start again once the screen is made, as 2.0.561 did, which loaded the page)
        gTRSignInURLStarted = NO;
        id me = [self retain], sv = [svc retain];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!gTRSignInURLStarted) {
                NSLog(@"[TubeReplacer] signin12: no sign-in URL from the service, starting the web login");
                @try { ((void (*)(id, SEL, id, id))objc_msgSend)(me, st, sv, TRWebLoginURL()); } @catch (NSException *e) { NSLog(@"[TubeReplacer] signin12: start threw %@", e); }
            }
            [me release]; [sv release];
        });
    }
    return vc;
}
-(void)service:(id)svc startSignInWithURL:(NSURL *)u {
    gTRSignInURLStarted = YES; gTRSignInURLStartedAt = [NSDate timeIntervalSinceReferenceDate];
    NSLog(@"[TubeReplacer] signin12: startSignInWithURL %@ -> web login", u);
    %orig(svc, TRWebLoginURL());
}
%end

// 12.x: say why an InnerTube call failed (the app only shows a generic message)
%hook YTBaseInnerTubeService
-(void)processErrorResponseWithRequestState:(id)state error:(NSError*)error {
    NSLog(@"[TubeReplacer] innertube error: %@", error);
    %orig;
}
%end

// 13.37 / 14: the sign-in screen is a WKWebView with a non persistent data store. That store is only readable
// through WKHTTPCookieStore (iOS 11+), and the tweak's account selector page and cookie swap were written for the
// UIWebView of 12.x / 13.02 (shared cookie jar), which the app still has: ask for that one.
%hook SSOConfiguration
-(BOOL)enableWebKit { return NO; }
// YouTube Music 1.10: its "fast setup" sign-in screen (SSOFastSetupSignInViewController) answers the web view's load requests itself,
// so the YouTube web login, the account selector page and the sign-in polyfills never reach it and the page spins forever.
// The plain SSOSignInViewController (what YouTube 12.x / 13.x show, and what works there) is used instead.
-(BOOL)enableFastSetup { if (%orig) NSLog(@"[TubeReplacer] signin12: fast setup sign-in screen off (plain sign-in screen)"); return NO; }
-(void)setEnableFastSetup:(BOOL)on { %orig(NO); }
%end

// The UIWebView sign-in page crashes on iOS 16/17 when a text field is focused: UIWebDocumentView -interactionAssistant creates the
// UITextInteractionAssistant, whose setup asks the keyboard for the very same assistant, which asks the web view again ... until the
// stack guard page is hit (SIGSEGV in _CFRuntimeCreateInstance, 28 nested frames). Answer the nested request with nil.
%hook UIWebDocumentView
-(id)interactionAssistant {
    static __unsafe_unretained id busy = nil;
    if (busy == self) return nil;
    id prev = busy; busy = self;
    id r = %orig;
    busy = prev;
    return r;
}
%end

// 14.x moved the sign-in advice, token and cookie requests into SSORPCService. Without an answer here the app asks
// Google's real server, which sends the modern login page that old iOS web views cannot run (Next does nothing).
%hook SSORPCService
-(void)requestAuthAdviceReauthenticating:(id)a service:(id)s callback:(void (^)(id, NSError *))callback {
    NSLog(@"[TubeReplacer] signin12: rpc auth advice requested (14.x), answering locally");
    id advice = [[NSClassFromString(@"SSOAuthAdvice") alloc] init];
    [advice setValue:[NSURL URLWithString:@"https://accounts.google.com/ServiceLogin?service=youtube&uilel=3&passive=true&continue=https://m.youtube.com/ytscframe&app=m&hl=en&next=%2F&hl=en&flowName=WebLiteSignIn"] forKey:l(@"URI")];
    [advice setValue:@(2) forKey:l(@"adviceCode")];
    [advice setValue:@"ChIiEAiDoPbg0jIQ-tua6twzGCESAzAuMQ" forKey:l(@"clientState")];
    @try { [NSClassFromString(@"SSOKeychain") setAuthAdviceState:@"ChIiEAiDoPbg0jIQ-tua6twzGCESAzAuMQ" error:nil]; } @catch (NSException *e) {}
    void (^cb)(id, NSError *) = [callback copy];
    dispatch_async(dispatch_get_main_queue(), ^{ if (cb) cb(advice, nil); [cb release]; [advice release]; });
}
-(void)requestTokenForIdentity:(id)ident scopes:(id)sc clientID:(id)cid extraParameters:(id)ex callback:(id)cb callbackQueue:(id)q {
    NSLog(@"[TubeReplacer] signin12: rpc token request scopes=%@ client=%@", sc, cid);
    %orig;
}
-(void)requestCookiesForIdentity:(id)ident targetURLs:(id)urls callback:(id)cb {
    NSLog(@"[TubeReplacer] signin12: rpc cookies request %@", urls);
    %orig;
}
-(void)exchangeAuthorizationCode:(id)code verifier:(id)v callback:(id)cb {
    NSLog(@"[TubeReplacer] signin12: rpc code exchange");
    %orig;
}
%end

// The signed-in cookies are the credentials and there is no token server to refresh against, so a failed refresh
// or an "invalid grant" must not forget the account (13.37 would mark it as needing re-authentication, which is
// what logged the account out again after every launch).
%hook SSOService
// YouTube Studio: signing in a picked identity asks Google for new auth advice (a dead server), fails and drops back to the
// "sign in" screen. The keychain identity already holds the signed-in cookies, so treat it as signed in straight away.
-(void)signInIdentity:(id)ident callback:(id)cb {
    if ([[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.google.ios.ytcreator"] && ident && cb) {
        NSLog(@"[TubeReplacer] signin12: Studio signInIdentity %@ -> signed in locally", ident);
        @try { SEL ms = NSSelectorFromString(@"markIdentityAsSignedIn:updateAuthAdvice:"); if ([self respondsToSelector:ms]) ((void (*)(id, SEL, id, BOOL))objc_msgSend)(self, ms, ident, NO); } @catch (NSException *e) { NSLog(@"[TubeReplacer] signin12: markIdentityAsSignedIn threw %@", e); }
        void (^c)(id, id) = [[cb copy] autorelease];
        dispatch_async(dispatch_get_main_queue(), ^{ c(ident, nil); });
        return;
    }
    %orig;
}
-(void)handleInvalidGrantForAuth:(id)auth {
    NSLog(@"[TubeReplacer] signin12: ignoring invalid grant for %@", [auth respondsToSelector:@selector(userEmail)] ? [auth userEmail] : auth);
}
-(void)accessTokenRefreshFailed:(id)note {
    NSLog(@"[TubeReplacer] signin12: ignoring failed token refresh %@", [note respondsToSelector:@selector(userInfo)] ? [note userInfo] : note);
}
-(void)finishEmbeddedSignInWithAuth:(id)auth expectedEmail:(id)email error:(NSError*)err callback:(id)cb {
    NSLog(@"[TubeReplacer] signin12: finishEmbeddedSignIn err=%@ email=%@", err, email);
    %orig;
}
%end

%hook SSOKeychain
+(id)identitiesForConfiguration:(id)cfg error:(NSError**)err {
    id r = %orig;
    NSLog(@"[TubeReplacer] signin12: keychain identities: %lu err=%@", (unsigned long)[r count], err ? *err : nil);
    return r;
}
// 15.x takes a logger argument
+(id)identitiesForConfiguration:(id)cfg logger:(id)logger error:(NSError**)err {
    id r = %orig;
    NSLog(@"[TubeReplacer] signin12: keychain identities: %lu err=%@", (unsigned long)[r count], err ? *err : nil);
    return r;
}
+(id)identitiesForConfiguration:(id)cfg restricted:(BOOL)restricted logger:(id)logger error:(NSError**)err {
    id r = %orig;
    NSLog(@"[TubeReplacer] signin12: keychain identities (restricted=%d): %lu err=%@", restricted, (unsigned long)[r count], err ? *err : nil);
    return r;
}
%end

// The account switcher's "Manage accounts" row: 10.x takes it as an argument of startSwitchAccount, 11 - 13 from this configuration flag
%hook SSOConfiguration
-(BOOL)enableManageOptionInAccountSelector { return YES; }
%end
%hook SSOAccountSelectorViewController
-(BOOL)disableAccountManagement { return NO; }
// 11.x reads the instance variable behind disableAccountManagement directly, so decide at this level (not while removing accounts)
-(BOOL)shouldShowAccountManagerOption {
    if ([self respondsToSelector:@selector(isRemoving)] && ((BOOL (*)(id, SEL))objc_msgSend)(self, @selector(isRemoving))) return %orig;
    return YES;
}
%end
%hook SSOInterfaceController
-(void)startSwitchAccount:(id)ident completed:(id)cb {
    SEL withManage = NSSelectorFromString(@"startSwitchAccount:showManageOption:completed:");
    if ([self respondsToSelector:withManage]) { ((void (*)(id, SEL, id, BOOL, id))objc_msgSend)(self, withManage, ident, YES, cb); return; }
    %orig;
}
%end


// 14.44+ asks for the sign-in advice through a different selector (the real server then answers with the Safari based
// flow, which hands back a code and no cookies). Answer every requestAuthAdvice...callback: variant of the sign-in services
// locally with the web login advice, whatever its argument list is.
static BOOL TRAnswerAdvice(id self_, SEL _cmd, id *args) {
    NSArray *parts = [NSStringFromSelector(_cmd) componentsSeparatedByString:@":"];
    NSInteger cbPos = -1;
    for (NSUInteger i = 0; i < [parts count] && i < 6; i++) if ([parts[i] hasSuffix:@"callback"]) cbPos = i;
    if (cbPos < 0 || !args[cbPos]) return NO;
    NSLog(@"[TubeReplacer] signin12: auth advice requested via %@ (14.44+), answering locally", NSStringFromSelector(_cmd));
    id advice = [[NSClassFromString(@"SSOAuthAdvice") alloc] init];
    [advice setValue:[NSURL URLWithString:@"https://accounts.google.com/ServiceLogin?service=youtube&uilel=3&passive=true&continue=https://m.youtube.com/ytscframe&app=m&hl=en&next=%2F&hl=en&flowName=WebLiteSignIn"] forKey:l(@"URI")];
    [advice setValue:@(2) forKey:l(@"adviceCode")];
    [advice setValue:@"ChIiEAiDoPbg0jIQ-tua6twzGCESAzAuMQ" forKey:l(@"clientState")];
    @try { [NSClassFromString(@"SSOKeychain") setAuthAdviceState:@"ChIiEAiDoPbg0jIQ-tua6twzGCESAzAuMQ" error:nil]; } @catch (NSException *e) {}
    void (^cb)(id, NSError *) = [args[cbPos] copy];
    dispatch_async(dispatch_get_main_queue(), ^{ cb(advice, nil); [cb release]; [advice release]; });
    return YES;
}
#define TRADV(N) \
static IMP orig_adv##N; \
static void tr_adv##N(id s, SEL c, id a0, id a1, id a2, id a3, id a4, id a5) { id args[6] = { a0, a1, a2, a3, a4, a5 }; if (!TRAnswerAdvice(s, c, args)) ((void (*)(id, SEL, id, id, id, id, id, id))orig_adv##N)(s, c, a0, a1, a2, a3, a4, a5); }
TRADV(0) TRADV(1) TRADV(2) TRADV(3)
__attribute__((constructor)) static void TRInstallAdviceHooks(void) {
    @autoreleasepool {
        NSSet *known = [NSSet setWithObjects:@"requestAuthAdviceReauthenticating:callback:", @"requestAuthAdviceReauthenticating:requestTrigger:service:callback:", @"requestAuthAdviceReauthenticating:service:callback:", nil];
        IMP fns[4] = { (IMP)tr_adv0, (IMP)tr_adv1, (IMP)tr_adv2, (IMP)tr_adv3 };
        IMP *origs[4] = { &orig_adv0, &orig_adv1, &orig_adv2, &orig_adv3 };
        int used = 0;
        for (NSString *cn in @[@"SSORPCService", @"SSOService"]) {
            Class cls = NSClassFromString(cn); if (!cls) continue;
            unsigned n = 0; Method *ms = class_copyMethodList(cls, &n);
            for (unsigned i = 0; i < n && used < 4; i++) {
                NSString *nm = NSStringFromSelector(method_getName(ms[i]));
                if (![nm hasPrefix:@"requestAuthAdvice"]) continue;
                NSLog(@"[TubeReplacer] signin12: advice selector on %@: %@", cn, nm);
                if ([known containsObject:nm] || [nm rangeOfString:@"callback:"].location == NSNotFound) continue;
                MSHookMessageEx(cls, method_getName(ms[i]), fns[used], origs[used]);
                used++;
            }
            free(ms);
        }
    }
}

// Diagnostic: which view takes a tap (the watch page's play button is dead on 15.40+): log the hit view and its parents for the first taps
%hook UIWindow
-(void)sendEvent:(UIEvent *)event {
    static int logged = 0;
    if (logged < 80 && [event type] == UIEventTypeTouches) {
        @try {
            for (UITouch *t in [event allTouches]) {
                if ([t phase] != UITouchPhaseBegan) continue;
                UIView *hit = [self hitTest:[t locationInView:self] withEvent:event];
                NSMutableString *chain = [NSMutableString string];
                int d = 0;
                for (UIView *v = hit; v && d < 9; v = [v superview], d++) {
                    CGRect f = [v convertRect:[v bounds] toView:nil];
                    [chain appendFormat:@" < %@(%d,%d %dx%d%@%@)", NSStringFromClass([v class]), (int)f.origin.x, (int)f.origin.y, (int)f.size.width, (int)f.size.height,
                        [v isUserInteractionEnabled] ? @"" : @" noUI", [v alpha] < 0.05 ? @" a0" : @""];
                }
                CGPoint p = [t locationInView:self];
                {
                    static int dumped = 0;
                    for (UIView *v = hit; v && dumped < 3; v = [v superview]) {
                        if (![NSStringFromClass([v class]) isEqualToString:@"YTMainAppVideoPlayerOverlayView"]) continue;
                        dumped++;
                        NSMutableString *tree = [NSMutableString string];
                        __block void (^walk)(UIView *, int) = nil;
                        walk = ^(UIView *x, int dd) {
                            if (dd > 4) return;
                            for (UIView *c in [x subviews]) {
                                CGRect f = [c convertRect:[c bounds] toView:nil];
                                [tree appendFormat:@"\n%*s%@(%d,%d %dx%d%@%@)", dd * 2, "", NSStringFromClass([c class]), (int)f.origin.x, (int)f.origin.y, (int)f.size.width, (int)f.size.height, [c isHidden] ? @" hidden" : @"", [c alpha] < 0.05 ? @" a0" : @""];
                                walk(c, dd + 1);
                            }
                        };
                        walk(v, 0);
                        NSLog(@"[TubeReplacer] player overlay views:%@", tree);
                        break;
                    }
                }
                logged++;
                NSLog(@"[TubeReplacer] tap (%d,%d) hit%@", (int)p.x, (int)p.y, chain);
            }
        } @catch (NSException *e) {}
    }
    %orig;
}
%end


// Diagnostic: what the player is given to play (first items of a session)
%hook AVPlayerItem
-(id)initWithAsset:(id)asset automaticallyLoadedAssetKeys:(id)keys {
    static int n = 0;
    if (n++ < 12) @try { NSLog(@"[TubeReplacer] player item for %@", [asset respondsToSelector:@selector(URL)] ? [asset performSelector:@selector(URL)] : asset); } @catch (NSException *e) {}
    return %orig;
}
-(id)initWithAsset:(id)asset {
    static int n = 0;
    if (n++ < 12) @try { NSLog(@"[TubeReplacer] player item for %@", [asset respondsToSelector:@selector(URL)] ? [asset performSelector:@selector(URL)] : asset); } @catch (NSException *e) {}
    return %orig;
}
-(id)initWithURL:(id)url {
    static int n = 0;
    if (n++ < 12) NSLog(@"[TubeReplacer] player item for URL %@", url);
    return %orig;
}
%end

// Diagnostic: why the player never starts (AVPlayerItem failures / error log entries)
__attribute__((constructor)) static void TRWatchPlayerItems(void) {
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    for (NSString *n in @[@"AVPlayerItemFailedToPlayToEndTimeNotification", @"AVPlayerItemNewErrorLogEntryNotification", @"AVPlayerItemPlaybackStalledNotification"]) {
        [nc addObserverForName:n object:nil queue:nil usingBlock:^(NSNotification *note) {
            @try {
                id err = [note userInfo][@"AVPlayerItemFailedToPlayToEndTimeErrorKey"];
                id item = [note object];
                id elog = [item respondsToSelector:@selector(errorLog)] ? [item performSelector:@selector(errorLog)] : nil;
                id log = [elog respondsToSelector:@selector(events)] ? [elog performSelector:@selector(events)] : nil;
                id last = [log lastObject];
                NSLog(@"[TubeReplacer] player item: %@ err=%@ lastError=%@ uri=%@", n, err, last ? [NSString stringWithFormat:@"%@ %@", [last valueForKey:@"errorStatusCode"], [last valueForKey:@"errorComment"]] : @"-", last ? [last valueForKey:@"URI"] : @"-");
            } @catch (NSException *e) {}
        }];
    }
}

// 10.x: the offline stream store has no managed object context (the app never opened it), and the player asks it for
// local streams before every video: [NSEntityDescription entityForName:inManagedObjectContext:nil] throws and kills the app.
// No context = no local streams, so answer with an empty list and the player falls back to the network stream.
%hook MLStreamStore
-(id)streamsWithMediaID:(id)mediaID {
    @try { return %orig; }
    @catch (NSException *e) {
        static int n = 0;
        if (n++ < 5) NSLog(@"[TubeReplacer] offline stream lookup failed (%@), playing from the network", [e reason]);
        return @[];
    }
}
%end
