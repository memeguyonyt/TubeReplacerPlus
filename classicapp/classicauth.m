// classicauth.m
// TubeReplacer - classic YouTube sign-in
//
// The classic app signs in with Google's long-dead ClientLogin (username/password).
// Instead we show a popup web view (like the App Store YouTube app's sign-in sheet)
// that runs Google's OAuth2 *device flow* with the YouTube TV client, the same
// scheme erievs/Lincoln uses:
//
//   1. POST oauth2.googleapis.com/device/code  -> user_code + verification_url
//   2. the user opens google.com/device (here in the web view, or in Safari / on
//      another device) and enters the code
//   3. we poll oauth2.googleapis.com/token until we get access + refresh tokens
//   4. tokens are stored; requests send "Authorization: Bearer <access token>"
//      with the TVHTML5 InnerTube client (see TRCMakeTVRequest).

#import "trlog.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import "classicauth.h"
#import "common/tls/TRTLS.h"
#import <CommonCrypto/CommonDigest.h>
#import <QuartzCore/QuartzCore.h>

// Public YouTube-TV OAuth client (the same one Lincoln and other open-source TV clients use).
static NSString *const kTRCClientID     = @"861556708454-d6dlm3lh05idd8npek18k6be8ba3oc68.apps.googleusercontent.com";
static NSString *const kTRCClientSecret = @"SboVhoG9s0rNafixCSGGKXAT";
static NSString *const kTRCScope        = @"http://gdata.youtube.com https://www.googleapis.com/auth/youtube";
static NSString *const kTRCTVKey        = @"AIzaSyDCU8hByM-4DrUqRUYnGn-3llEO78bcxq8";
static NSString *const kTRCDefaultsKey  = @"TubeReplacerClassicAuth";

NSString *const kTRCCookieToken = @"cookie-session";
NSString *const TRCSignedInStateDidChangeNotification = @"TRCSignedInStateDidChangeNotification";

#pragma mark - Token store

static NSMutableDictionary *TRCLoadTokens(void) {
    NSDictionary *d = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kTRCDefaultsKey];
    return d ? [[d mutableCopy] autorelease] : nil;
}

static void TRCStoreTokens(NSDictionary *d) {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    if (d) [u setObject:d forKey:kTRCDefaultsKey]; else [u removeObjectForKey:kTRCDefaultsKey];
    [u synchronize];
}

#pragma mark - Cookie session (signed in through Google's web sign-in, like the YouTube app)

// youtube.com cookies saved at sign-in (name -> value); when present they are the credentials
static NSDictionary *TRCCookieSession(void) {
    NSDictionary *c = TRCLoadTokens()[@"cookies"];
    return ([c isKindOfClass:[NSDictionary class]] && [c[@"SAPISID"] length]) ? c : nil;
}
BOOL TRCUsesCookies(void) { return TRCCookieSession() != nil; }

static NSString *TRCSapisidHash(NSString *sapisid, NSString *origin) {
    long long ts = (long long)[[NSDate date] timeIntervalSince1970];
    NSString *in = [NSString stringWithFormat:@"%lld %@ %@", ts, sapisid, origin];
    NSData *d = [in dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char h[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1([d bytes], (CC_LONG)[d length], h);
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", h[i]];
    return [NSString stringWithFormat:@"SAPISIDHASH %lld_%@", ts, hex];
}

// signs a youtube.com request in: the saved cookies + SAPISIDHASH, or the OAuth token as Bearer
void TRCAuthorizeWebRequest(NSMutableURLRequest *r) {
    NSDictionary *c = TRCCookieSession();
    if (c) {
        NSMutableArray *parts = [NSMutableArray array];
        for (NSString *k in c) [parts addObject:[NSString stringWithFormat:@"%@=%@", k, c[k]]];
        [r setHTTPShouldHandleCookies:NO];
        [r setValue:[parts componentsJoinedByString:@"; "] forHTTPHeaderField:@"Cookie"];
        [r setValue:TRCSapisidHash(c[@"SAPISID"], @"https://www.youtube.com") forHTTPHeaderField:@"Authorization"];
        [r setValue:@"https://www.youtube.com" forHTTPHeaderField:@"X-Origin"];
        [r setValue:@"https://www.youtube.com" forHTTPHeaderField:@"Origin"];
        [r setValue:@"0" forHTTPHeaderField:@"X-Goog-AuthUser"];
        return;
    }
    NSString *t = TRCValidAccessToken();
    if ([t length]) [r setValue:[NSString stringWithFormat:@"Bearer %@", t] forHTTPHeaderField:@"Authorization"];
}

BOOL TRCSignedIn(void) {
    if (TRCCookieSession()) return YES;
    return [TRCLoadTokens()[@"refresh_token"] length] > 0 || [TRCLoadTokens()[@"access_token"] length] > 0;
}

NSString *TRCAccountName(void) {
    NSString *n = TRCLoadTokens()[@"name"];
    return [n length] ? n : @"YouTube";
}

static NSString *TRCFormEncode(NSDictionary *params) {
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *k in params) {
        NSString *v = params[k];
        CFStringRef enc = CFURLCreateStringByAddingPercentEscapes(NULL, (CFStringRef)v, NULL, (CFStringRef)@"!*'();:@&=+$,/?%#[]", kCFStringEncodingUTF8);
        [parts addObject:[NSString stringWithFormat:@"%@=%@", k, (NSString *)enc]];
        CFRelease(enc);
    }
    return [parts componentsJoinedByString:@"&"];
}

static NSMutableURLRequest *TRCFormRequest(NSString *url, NSDictionary *params) {
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]
                                                     cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                 timeoutInterval:20.0];
    [r setHTTPMethod:@"POST"];
    [r setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    [r setHTTPBody:[TRCFormEncode(params) dataUsingEncoding:NSUTF8StringEncoding]];
    return r;
}

static void TRCSaveTokenResponse(NSDictionary *resp) {
    NSMutableDictionary *t = TRCLoadTokens() ?: [NSMutableDictionary dictionary];
    if ([resp[@"access_token"] length]) t[@"access_token"] = resp[@"access_token"];
    if ([resp[@"refresh_token"] length]) t[@"refresh_token"] = resp[@"refresh_token"];
    double life = [resp[@"expires_in"] doubleValue];
    t[@"expires_at"] = @([[NSDate date] timeIntervalSince1970] + (life > 120 ? life - 60 : 60));
    TRCStoreTokens(t);
}

// Returns a usable access token, refreshing it (synchronously) if it has expired.
NSString *TRCValidAccessToken(void) {
    NSMutableDictionary *t = TRCLoadTokens();
    if (!t) return nil;
    if (TRCCookieSession()) return kTRCCookieToken; // signed in with cookies: callers sign their requests with TRCAuthorizeWebRequest
    NSString *access = t[@"access_token"];
    double expires = [t[@"expires_at"] doubleValue];
    if ([access length] && expires > [[NSDate date] timeIntervalSince1970]) return access;

    NSString *refresh = t[@"refresh_token"];
    if (![refresh length]) return [access length] ? access : nil;

    NSURLResponse *resp = nil; NSError *err = nil;
    NSMutableURLRequest *req = TRCFormRequest(@"https://oauth2.googleapis.com/token", @{
        @"client_id": kTRCClientID, @"client_secret": kTRCClientSecret,
        @"refresh_token": refresh, @"grant_type": @"refresh_token" });
    [req setTimeoutInterval:15.0];
    NSInteger tc = 0;
    NSData *data = TRTLSAvailable() ? TRTLSSendRequest(req, &tc) : nil; // iPhone OS 3 / iOS 4: the tweak's own TLS
    if (!data) data = [NSURLConnection sendSynchronousRequest:req returningResponse:&resp error:&err];
    id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if ([json isKindOfClass:[NSDictionary class]] && [json[@"access_token"] length]) {
        TRCSaveTokenResponse(json);
        NSLog(@"[TubeReplacerClassic] refreshed access token");
        return json[@"access_token"];
    }
    NSLog(@"[TubeReplacerClassic] token refresh failed: %@ %@", err, json);
    // A revoked refresh token means we are no longer signed in.
    if ([json isKindOfClass:[NSDictionary class]] && [json[@"error"] isEqualToString:@"invalid_grant"]) {
        TRCSignOut();
        return nil;
    }
    return [access length] ? access : nil;
}

static void TRCClearGoogleCookies(void) {
    NSHTTPCookieStorage *st = [NSHTTPCookieStorage sharedHTTPCookieStorage];
    for (NSHTTPCookie *ck in [[[st cookies] copy] autorelease]) {
        NSString *d = [[ck domain] lowercaseString];
        if ([d rangeOfString:@"youtube.com"].location != NSNotFound || [d rangeOfString:@"google."].location != NSNotFound) [st deleteCookie:ck];
    }
}

void TRCSignOut(void) {
    if (TRCCookieSession()) TRCClearGoogleCookies();
    TRCStoreTokens(nil);
    [[NSNotificationCenter defaultCenter] postNotificationName:TRCSignedInStateDidChangeNotification object:nil];
}

#pragma mark - Authenticated InnerTube (TV) requests

NSMutableURLRequest *TRCMakeTVRequest(NSString *endpoint, NSDictionary *extraBody, NSString *params) {
    NSString *token = TRCValidAccessToken();
    if (![token length]) return nil;
    if (TRCCookieSession()) {
        // signed in through the web: the same request as the desktop site, carried by the account's cookies
        NSMutableDictionary *body = [NSMutableDictionary dictionaryWithDictionary:extraBody ?: @{}];
        if ([params length]) body[@"params"] = [params stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding] ?: params;
        body[@"context"] = @{ @"client": @{ @"hl": @"en", @"gl": @"US", @"clientName": @"WEB", @"clientVersion": @"2.20250312.04.00" } };
        NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"https://www.youtube.com/youtubei/v1/%@?prettyPrint=false", endpoint]]
                                                         cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:30.0];
        [r setHTTPMethod:@"POST"];
        [r setHTTPBody:[NSJSONSerialization dataWithJSONObject:body options:0 error:nil]];
        [r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        [r setValue:@"Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36" forHTTPHeaderField:@"User-Agent"];
        [r setValue:@"1" forHTTPHeaderField:@"X-YouTube-Client-Name"];
        [r setValue:@"2.20250312.04.00" forHTTPHeaderField:@"X-YouTube-Client-Version"];
        TRCAuthorizeWebRequest(r);
        return r;
    }

    NSDictionary *client = @{
        @"hl": @"en", @"gl": @"US", @"deviceMake": @"Samsung", @"deviceModel": @"SmartTV",
        @"userAgent": @"Mozilla/5.0 (SMART-TV; Linux; Tizen 5.0) AppleWebKit/538.1 (KHTML, like Gecko) Version/5.0 NativeTVAds Safari/538.1,gzip(gfe)",
        @"clientName": @"TVHTML5", @"clientVersion": @"7.20250209.19.00", @"osName": @"Tizen", @"osVersion": @"5.0",
        @"platform": @"TV", @"clientFormFactor": @"UNKNOWN_FORM_FACTOR", @"screenPixelDensity": @1 };
    NSMutableDictionary *body = [NSMutableDictionary dictionaryWithObject:@{ @"client": client } forKey:@"context"];
    [body addEntriesFromDictionary:extraBody];

    NSMutableString *url = [NSMutableString stringWithFormat:@"https://www.googleapis.com/youtubei/v1/%@?key=%@", endpoint, kTRCTVKey];
    if ([params length]) [url appendFormat:@"&params=%@", params];

    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]
                                                     cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                 timeoutInterval:30.0];
    [r setHTTPMethod:@"POST"];
    [r setHTTPBody:[NSJSONSerialization dataWithJSONObject:body options:0 error:nil]];
    [r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [r setValue:[NSString stringWithFormat:@"Bearer %@", token] forHTTPHeaderField:@"Authorization"];
    [r setValue:client[@"userAgent"] forHTTPHeaderField:@"User-Agent"];
    return r;
}

// Best-effort display name for the signed-in account.
static void TRCFetchAccountName(void (^done)(NSString *name)) {
    NSMutableURLRequest *req = TRCMakeTVRequest(@"account/accounts_list", @{}, nil);
    if (!req) { done(nil); return; }
    [NSURLConnection sendAsynchronousRequest:req queue:([NSOperationQueue respondsToSelector:@selector(mainQueue)] ? [NSOperationQueue mainQueue] : nil)
                           completionHandler:^(NSURLResponse *r, NSData *data, NSError *e) {
        NSString *found = nil;
        id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        // depth-first search for accountName.simpleText
        NSMutableArray *stack = json ? [NSMutableArray arrayWithObject:json] : [NSMutableArray array];
        while ([stack count] && !found) {
            id n = [stack lastObject]; [stack removeLastObject];
            if ([n isKindOfClass:[NSDictionary class]]) {
                id an = n[@"accountName"];
                if ([an isKindOfClass:[NSDictionary class]] && [an[@"simpleText"] length]) { found = an[@"simpleText"]; break; }
                [stack addObjectsFromArray:[n allValues]];
            } else if ([n isKindOfClass:[NSArray class]]) {
                [stack addObjectsFromArray:n];
            }
        }
        done(found);
    }];
}

#pragma mark - Telling the classic framework we're signed in

BOOL gTRCApplyingState = NO; // set while we hand the account to the app (its setters then are ours, not a sign-out)
void TRCApplySignedInState(void) {
    NSDictionary *t = TRCLoadTokens();
    if (!t) return;
    id auth = [NSClassFromString(@"YTAccountAuthenticator") performSelector:NSSelectorFromString(@"sharedAuthenticator")];
    if (!auth) return;
    NSString *name = TRCAccountName();
    gTRCApplyingState = YES;
    [auth performSelector:NSSelectorFromString(@"setAccount:") withObject:name];
    [auth performSelector:NSSelectorFromString(@"setAccountToken:") withObject:(t[@"access_token"] ?: @"token")];
    [auth performSelector:NSSelectorFromString(@"setAccountTokenDate:") withObject:[NSDate date]];
    [auth performSelector:NSSelectorFromString(@"setAccountYouTubeName:") withObject:name];
    gTRCApplyingState = NO;
    // Posts the notification that moves the app into its signed-in state.
    if ([auth respondsToSelector:NSSelectorFromString(@"_postNewAccountTokenAvailable")])
        [auth performSelector:NSSelectorFromString(@"_postNewAccountTokenAvailable")];
    [[NSNotificationCenter defaultCenter] postNotificationName:TRCSignedInStateDidChangeNotification object:nil];
}

#pragma mark - Sign-in popup

// the navigation controller currently showing the popup (unretained)
static UINavigationController *sTRCNav = nil;

@interface TRCSignInViewController : UIViewController <UIWebViewDelegate> {
    UIWebView *_web;
    NSString *_deviceCode;
    NSString *_userCode;
    NSString *_verificationURL;
    NSTimeInterval _interval;
    NSTimer *_timer;
    BOOL _polling;
    BOOL _finished;
    BOOL _showingGoogle;
}
@end

static NSString *TRCHTMLEscape(NSString *s) {
    s = [s stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"];
    s = [s stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"];
    return [s stringByReplacingOccurrencesOfString:@">" withString:@"&gt;"];
}

static NSString *TRCPage(NSString *body) {
    return [NSString stringWithFormat:
        @"<html><head><meta name='viewport' content='width=device-width, initial-scale=1.0, maximum-scale=1.0'>"
        "<style>body{font-family:Helvetica,Arial,sans-serif;background:#f1f1f1;color:#222;margin:0;padding:16px;text-align:center}"
        "h1{font-size:20px;margin:6px 0 14px}p{font-size:15px;line-height:1.4;margin:8px 0}"
        ".code{font-size:34px;font-weight:bold;letter-spacing:4px;background:#fff;border:1px solid #ccc;border-radius:8px;padding:14px 6px;margin:12px 0}"
        ".url{font-weight:bold;color:#cc181e}"
        "a.btn{display:block;margin:10px 0;padding:13px;border-radius:8px;background:#cc181e;color:#fff;text-decoration:none;font-weight:bold;font-size:16px}"
        "a.alt{background:#fff;color:#cc181e;border:1px solid #cc181e}"
        "#status{margin-top:14px;font-size:14px;color:#555}</style>"
        "<script>function setStatus(t){document.getElementById('status').innerHTML=t}</script>"
        "</head><body>%@</body></html>", body];
}

// dismissing a modal: -dismissViewControllerAnimated:completion: is iOS 5+
static void TRCDismiss(UIViewController *vc) {
    if ([vc respondsToSelector:@selector(dismissViewControllerAnimated:completion:)]) [vc dismissViewControllerAnimated:YES completion:nil];
    else [vc dismissModalViewControllerAnimated:YES];
}

@implementation TRCSignInViewController

- (void)dealloc {
    sTRCNav = nil;
    [self cancelTimer];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    _web.delegate = nil;
    [_web release]; [_deviceCode release]; [_userCode release]; [_verificationURL release];
    [super dealloc];
}

- (void)loadView {
    _web = [[UIWebView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
    _web.delegate = self;
    _web.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _web.scalesPageToFit = NO;
    _web.backgroundColor = [UIColor colorWithWhite:0.945 alpha:1.0];
    self.view = _web;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Sign in to YouTube";
    self.navigationItem.leftBarButtonItem = [[[UIBarButtonItem alloc] initWithTitle:@"Cancel" style:UIBarButtonItemStyleBordered
                                                                             target:self action:@selector(cancel)] autorelease];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(appBecameActive)
                                                 name:UIApplicationDidBecomeActiveNotification object:nil];
    [self showMessage:@"Contacting Google…"];
    [self requestDeviceCode];
}

- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o { return YES; }

- (void)showMessage:(NSString *)msg {
    _showingGoogle = NO;
    [_web loadHTMLString:TRCPage([NSString stringWithFormat:@"<h1>Sign in to YouTube</h1><p>%@</p>", TRCHTMLEscape(msg)])
                 baseURL:[NSURL URLWithString:@"http://tubereplacer.local/"]];
}

- (void)showCode {
    _showingGoogle = NO;
    NSString *body = [NSString stringWithFormat:
        @"<h1>Sign in to YouTube</h1>"
        "<p>1. Go to <span class='url'>%@</span></p>"
        "<p>2. Enter this code:</p><div class='code'>%@</div>"
        "<p>3. Pick your Google account and allow access.</p>"
        "<a class='btn' href='trc://inapp'>Open Google sign-in here</a>"
        "<a class='btn alt' href='trc://safari'>Open in Safari</a>"
        "<a class='btn alt' href='trc://copy'>Copy code</a>"
        "<div id='status'>Waiting for you to finish sign-in…</div>",
        TRCHTMLEscape(_verificationURL ?: @"google.com/device"), TRCHTMLEscape(_userCode ?: @"")];
    [_web loadHTMLString:TRCPage(body) baseURL:[NSURL URLWithString:@"http://tubereplacer.local/"]];
    self.navigationItem.rightBarButtonItem = nil;
}

- (void)setStatus:(NSString *)text {
    if (_showingGoogle) return;
    NSString *js = [NSString stringWithFormat:@"setStatus(\"%@\")",
                    [[text stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"] stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""]];
    [_web stringByEvaluatingJavaScriptFromString:js];
}

#pragma mark Device flow

- (void)requestDeviceCode {
    NSMutableURLRequest *req = TRCFormRequest(@"https://oauth2.googleapis.com/device/code",
                                              @{ @"client_id": kTRCClientID, @"scope": kTRCScope });
    [NSURLConnection sendAsynchronousRequest:req queue:([NSOperationQueue respondsToSelector:@selector(mainQueue)] ? [NSOperationQueue mainQueue] : nil)
                           completionHandler:^(NSURLResponse *r, NSData *data, NSError *err) {
        id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if (![json isKindOfClass:[NSDictionary class]] || ![json[@"user_code"] length]) {
            NSLog(@"[TubeReplacerClassic] device code request failed: %@ %@", err, json);
            [self showMessage:@"Couldn't reach Google. Check your connection and try again."];
            return;
        }
        [_deviceCode release]; _deviceCode = [json[@"device_code"] copy];
        [_userCode release]; _userCode = [json[@"user_code"] copy];
        [_verificationURL release]; _verificationURL = [(json[@"verification_url"] ?: @"https://www.google.com/device") copy];
        _interval = MAX(5.0, [json[@"interval"] doubleValue]);
        NSLog(@"[TubeReplacerClassic] device code obtained (interval %.0fs)", _interval);
        [self showCode];
        [self scheduleNextPoll];
    }];
}

// The timer is owned (retained) here: a one-shot NSTimer is released by the run loop after
// it fires, so an unretained pointer would dangle and crash on the next -invalidate.
- (void)cancelTimer {
    [_timer invalidate];
    [_timer release];
    _timer = nil;
}

- (void)scheduleNextPoll {
    [self cancelTimer];
    if (_finished) return;
    _timer = [[NSTimer scheduledTimerWithTimeInterval:_interval target:self selector:@selector(poll) userInfo:nil repeats:NO] retain];
}

- (void)appBecameActive {
    // Coming back from Safari: check straight away instead of waiting for the timer.
    if (_deviceCode && !_finished) [self poll];
}

- (void)poll {
    if (_finished || _polling || !_deviceCode) return;
    [self cancelTimer]; // a direct call (e.g. returning from Safari) replaces the scheduled one
    _polling = YES;
    NSMutableURLRequest *req = TRCFormRequest(@"https://oauth2.googleapis.com/token", @{
        @"client_id": kTRCClientID, @"client_secret": kTRCClientSecret, @"device_code": _deviceCode,
        @"grant_type": @"urn:ietf:params:oauth:grant-type:device_code" });
    [NSURLConnection sendAsynchronousRequest:req queue:([NSOperationQueue respondsToSelector:@selector(mainQueue)] ? [NSOperationQueue mainQueue] : nil)
                           completionHandler:^(NSURLResponse *r, NSData *data, NSError *err) {
        _polling = NO;
        if (_finished) return;
        id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        NSDictionary *d = [json isKindOfClass:[NSDictionary class]] ? json : nil;

        if ([d[@"access_token"] length]) {
            [self finishWithTokens:d];
            return;
        }
        NSString *e = d[@"error"];
        if ([e isEqualToString:@"slow_down"]) _interval += 5.0;
        if ([e isEqualToString:@"access_denied"]) {
            [self showMessage:@"Sign-in was cancelled. Close this and try again."]; _finished = YES; return;
        }
        if ([e isEqualToString:@"expired_token"] || [e isEqualToString:@"invalid_grant"]) {
            [self showMessage:@"That code expired. Close this and try again."]; _finished = YES; return;
        }
        // authorization_pending (or a network blip): keep waiting
        [self scheduleNextPoll];
    }];
}

- (void)finishWithTokens:(NSDictionary *)tokens {
    _finished = YES;
    [self cancelTimer];
    TRCSaveTokenResponse(tokens);
    NSLog(@"[TubeReplacerClassic] signed in (refresh token: %@)", [tokens[@"refresh_token"] length] ? @"yes" : @"no");
    [self showMessage:@"Signed in! One moment…"];
    TRCFetchAccountName(^(NSString *name) {
        if ([name length]) {
            NSMutableDictionary *t = TRCLoadTokens();
            t[@"name"] = name;
            TRCStoreTokens(t);
        }
        TRCApplySignedInState();
        TRCDismiss(self);
    });
}

#pragma mark UI actions

- (void)cancel {
    _finished = YES;
    [self cancelTimer];
    TRCDismiss(self);
}

- (void)backToCode {
    [self showCode];
}

- (BOOL)webView:(UIWebView *)w shouldStartLoadWithRequest:(NSURLRequest *)request navigationType:(UIWebViewNavigationType)type {
    NSURL *url = [request URL];
    if ([[url scheme] isEqualToString:@"trc"]) {
        NSString *host = [url host];
        NSString *verify = _verificationURL ?: @"https://www.google.com/device";
        if ([host isEqualToString:@"safari"]) {
            [[UIApplication sharedApplication] openURL:[NSURL URLWithString:verify]];
        } else if ([host isEqualToString:@"copy"]) {
            [UIPasteboard generalPasteboard].string = _userCode ?: @"";
            [self setStatus:@"Code copied."];
        } else if ([host isEqualToString:@"inapp"]) {
            _showingGoogle = YES;
            self.navigationItem.rightBarButtonItem = [[[UIBarButtonItem alloc] initWithTitle:@"Show code" style:UIBarButtonItemStyleBordered
                                                                                       target:self action:@selector(backToCode)] autorelease];
            [_web loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:verify]]];
        }
        return NO;
    }
    return YES;
}

@end

#pragma mark - Presenting

static UIViewController *TRCControllerOfView(UIView *v, int depth) {
    for (UIResponder *r = v; r; r = [r nextResponder])
        if ([r isKindOfClass:[UIViewController class]]) return (UIViewController *)r;
    if (depth > 3) return nil;
    for (UIView *sub in [v subviews]) {
        UIViewController *c = TRCControllerOfView(sub, depth + 1);
        if (c) return c;
    }
    return nil;
}

static UIViewController *TRCTopViewController(void) {
    UIApplication *app = [UIApplication sharedApplication];
    UIViewController *vc = nil;
    // the first classic versions have no rootViewController: look through every window
    NSMutableArray *windows = [NSMutableArray arrayWithObject:app.keyWindow ?: (id)[NSNull null]];
    for (UIWindow *w in [[app windows] reverseObjectEnumerator]) [windows addObject:w];
    for (id w in windows) {
        if (![w isKindOfClass:[UIWindow class]]) continue;
        vc = [w respondsToSelector:@selector(rootViewController)] ? [(UIWindow *)w rootViewController] : nil; // iOS 4+
        if (!vc) vc = TRCControllerOfView(w, 0);
        if (vc) break;
    }
    if (!vc) {
        id controller = [NSClassFromString(@"YTController") performSelector:NSSelectorFromString(@"sharedController")];
        if ([controller respondsToSelector:NSSelectorFromString(@"tabBarController")])
            vc = [controller performSelector:NSSelectorFromString(@"tabBarController")];
    }
    // presentedViewController is iOS 5+: on iOS 4 the modal is the modalViewController
    if ([vc respondsToSelector:@selector(presentedViewController)]) { while (vc.presentedViewController) vc = vc.presentedViewController; }
    else { while (vc.modalViewController) vc = vc.modalViewController; }
    return vc;
}

static void TRCPresentSignInAttempt(int attempt) {
    if (attempt == 0) NSLog(@"[TubeReplacerClassic] presenting sign-in popup");
    dispatch_async(dispatch_get_main_queue(), ^{
        // Already showing?
        if (sTRCNav && (([sTRCNav respondsToSelector:@selector(presentingViewController)] && sTRCNav.presentingViewController) || sTRCNav.view.window)) return;

        UIViewController *top = TRCTopViewController();
        if (!top) {
            // early in the launch there is nothing to present from yet: try again shortly
            if (attempt < 20) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ TRCPresentSignInAttempt(attempt + 1); });
            } else NSLog(@"[TubeReplacerClassic] no view controller to present sign-in from");
            return;
        }

        TRCSignInViewController *vc = [[[TRCSignInViewController alloc] init] autorelease];
        UINavigationController *nav = [[[UINavigationController alloc] initWithRootViewController:vc] autorelease];
        nav.navigationBar.tintColor = [UIColor colorWithRed:0.8 green:0.09 blue:0.12 alpha:1.0];
        if ([nav respondsToSelector:@selector(setModalPresentationStyle:)]) nav.modalPresentationStyle = UIModalPresentationFormSheet; // iOS 3.2+
        sTRCNav = nav; // not retained; cleared in -dealloc of the sign-in controller
        if ([top respondsToSelector:@selector(presentViewController:animated:completion:)])
            [top presentViewController:nav animated:YES completion:nil];
        else
            [top presentModalViewController:nav animated:YES];
    });
}

#pragma mark - "YouTube Password" popup with Google's own sign-in page

// The classic app's sign-in look: the blue "YouTube Password" alert, holding a web view with Google's own sign-in page
// (the same page and flow the YouTube app's sign-in uses). When Google hands the browser back to YouTube, the account's
// youtube.com cookies are saved and the app is signed in with them.
static NSString *const kTRCSignInTitle = @"YouTube Password";
static NSString *const kTRCSignInURL = @"https://accounts.google.com/ServiceLogin?service=youtube&uilel=3&passive=true&continue=https%3A%2F%2Fm.youtube.com%2Fytscframe&app=m&hl=en&next=%2F&flowName=WebLiteSignIn";

// Drawn here rather than with UIAlertView: an alert lives in its own window, and a web page inside it never gets the
// keyboard's typing. This one sits in the app's own window and only looks like the classic alert.
@interface TRCSignInAlert : NSObject <UIWebViewDelegate> {
@public
    UIView *_overlay;   // full-screen dimming, holds the box
    UIView *_box;       // the blue alert box
    UILabel *_title;
    UIButton *_cancel;
    UIButton *_code;    // "Use a Code": the device-code sign-in instead of Google's page
    UIWebView *_web;
    BOOL _finished;
    CGFloat _kbTop;     // top of the keyboard in the overlay (0 = no keyboard)
}
- (void)show;
@end

static TRCSignInAlert *sTRCAlert = nil; // retained while on screen

@implementation TRCSignInAlert

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    _web.delegate = nil; [_web stopLoading];
    [_overlay release]; [_box release]; [_title release]; [_cancel release]; [_code release]; [_web release];
    [super dealloc];
}

static UIImage *TRCButtonImage(BOOL pressed) {
    CGSize sz = CGSizeMake(20, 44);
    if (&UIGraphicsBeginImageContextWithOptions) UIGraphicsBeginImageContextWithOptions(sz, NO, 0); else UIGraphicsBeginImageContext(sz); // iOS 4+
    CGContextRef c = UIGraphicsGetCurrentContext();
    UIBezierPath *p = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(0.5, 0.5, sz.width - 1, sz.height - 1) cornerRadius:6];
    [p addClip];
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGFloat comps[] = { pressed ? 0.30 : 0.55, pressed ? 0.36 : 0.60, pressed ? 0.52 : 0.75, 1.0,
                        pressed ? 0.16 : 0.27, pressed ? 0.21 : 0.32, pressed ? 0.38 : 0.52, 1.0,
                        pressed ? 0.12 : 0.20, pressed ? 0.16 : 0.25, pressed ? 0.32 : 0.45, 1.0 };
    CGFloat locs[] = { 0, 0.5, 1 };
    CGGradientRef g = CGGradientCreateWithColorComponents(cs, comps, locs, 3);
    CGContextDrawLinearGradient(c, g, CGPointMake(0, 0), CGPointMake(0, sz.height), 0);
    CGGradientRelease(g); CGColorSpaceRelease(cs);
    [[UIColor colorWithWhite:1 alpha:0.35] setStroke];
    [p setLineWidth:1]; [p stroke];
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return [img stretchableImageWithLeftCapWidth:9 topCapHeight:0];
}

- (void)show {
    // a fresh sign-in: no leftover Google / YouTube cookies in the web view
    TRCClearGoogleCookies();
    UIWindow *win = [[UIApplication sharedApplication] keyWindow] ?: [[[UIApplication sharedApplication] windows] lastObject];
    if (!win) return;
    _overlay = [[UIView alloc] initWithFrame:win.bounds];
    _overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _overlay.backgroundColor = [UIColor colorWithWhite:0 alpha:0.45];

    _box = [[UIView alloc] initWithFrame:CGRectZero];
    _box.layer.cornerRadius = 10;
    _box.layer.borderWidth = 2;
    _box.layer.borderColor = [UIColor colorWithWhite:0.92 alpha:0.9].CGColor;
    if ([_box.layer respondsToSelector:@selector(setShadowOpacity:)]) { // iOS 3.2+
        _box.layer.shadowColor = [UIColor blackColor].CGColor;
        _box.layer.shadowOpacity = 0.6; _box.layer.shadowRadius = 8; _box.layer.shadowOffset = CGSizeMake(0, 4);
    }
    CAGradientLayer *bg = [CAGradientLayer layer];
    bg.colors = @[ (id)[UIColor colorWithRed:0.18 green:0.24 blue:0.45 alpha:0.97].CGColor,
                   (id)[UIColor colorWithRed:0.07 green:0.11 blue:0.29 alpha:0.97].CGColor ];
    bg.cornerRadius = 9;
    bg.name = @"bg";
    [_box.layer insertSublayer:bg atIndex:0];
    CAGradientLayer *gloss = [CAGradientLayer layer]; // the shine across the top of the old alerts
    gloss.colors = @[ (id)[UIColor colorWithWhite:1 alpha:0.28].CGColor, (id)[UIColor colorWithWhite:1 alpha:0.06].CGColor ];
    gloss.cornerRadius = 9;
    gloss.name = @"gloss";
    [_box.layer insertSublayer:gloss above:bg];

    _title = [[UILabel alloc] initWithFrame:CGRectZero];
    _title.text = kTRCSignInTitle;
    _title.font = [UIFont boldSystemFontOfSize:18];
    _title.textColor = [UIColor whiteColor];
    _title.backgroundColor = [UIColor clearColor];
    _title.textAlignment = (NSTextAlignment)1;
    _title.shadowColor = [UIColor colorWithWhite:0 alpha:0.6]; _title.shadowOffset = CGSizeMake(0, -1);
    [_box addSubview:_title];

    _web = [[UIWebView alloc] initWithFrame:CGRectZero];
    _web.delegate = self;
    _web.scalesPageToFit = YES;
    _web.backgroundColor = [UIColor whiteColor];
    _web.layer.cornerRadius = 6; _web.clipsToBounds = YES;
    [_box addSubview:_web];

    _cancel = [[UIButton buttonWithType:UIButtonTypeCustom] retain];
    [_cancel setTitle:@"Cancel" forState:UIControlStateNormal];
    _cancel.titleLabel.font = [UIFont boldSystemFontOfSize:18];
    [_cancel setTitleShadowColor:[UIColor colorWithWhite:0 alpha:0.6] forState:UIControlStateNormal];
    _cancel.titleLabel.shadowOffset = CGSizeMake(0, -1);
    [_cancel setBackgroundImage:TRCButtonImage(NO) forState:UIControlStateNormal];
    [_cancel setBackgroundImage:TRCButtonImage(YES) forState:UIControlStateHighlighted];
    [_cancel addTarget:self action:@selector(cancelTapped) forControlEvents:UIControlEventTouchUpInside];
    [_box addSubview:_cancel];

    // Google's sign-in page can fail in the old web views: offer the code sign-in (google.com/device on another device)
    _code = [[UIButton buttonWithType:UIButtonTypeCustom] retain];
    [_code setTitle:@"Use a Code" forState:UIControlStateNormal];
    _code.titleLabel.font = [UIFont boldSystemFontOfSize:18];
    [_code setTitleShadowColor:[UIColor colorWithWhite:0 alpha:0.6] forState:UIControlStateNormal];
    _code.titleLabel.shadowOffset = CGSizeMake(0, -1);
    [_code setBackgroundImage:TRCButtonImage(NO) forState:UIControlStateNormal];
    [_code setBackgroundImage:TRCButtonImage(YES) forState:UIControlStateHighlighted];
    [_code addTarget:self action:@selector(codeTapped) forControlEvents:UIControlEventTouchUpInside];
    [_box addSubview:_code];

    [_overlay addSubview:_box];
    [win addSubview:_overlay];
    [self layout];

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(keyboardWillShow:) name:UIKeyboardWillShowNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(keyboardWillHide:) name:UIKeyboardWillHideNotification object:nil];
    [_web loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:kTRCSignInURL]]];

    // the old alerts' pop-in
    _overlay.alpha = 0;
    _box.transform = CGAffineTransformMakeScale(0.6, 0.6);
    [UIView animateWithDuration:0.15 animations:^{ _overlay.alpha = 1; _box.transform = CGAffineTransformMakeScale(1.05, 1.05); }
                     completion:^(BOOL f) { [UIView animateWithDuration:0.1 animations:^{ _box.transform = CGAffineTransformIdentity; }]; }];
}

// full height when there is no keyboard; above the keyboard while it is up
- (void)layout {
    CGRect b = _overlay.bounds;
    CGFloat w = MIN(284, b.size.width - 24);
    CGFloat top = 26, bottom = _kbTop > 0 ? _kbTop - 6 : b.size.height - 30;
    CGFloat h = MAX(200, bottom - top);
    CGRect bf = CGRectMake(floor((b.size.width - w) / 2), top, w, h);
    _box.transform = CGAffineTransformIdentity;
    _box.frame = bf;
    if ([_box.layer respondsToSelector:@selector(setShadowPath:)] && NSClassFromString(@"UIBezierPath")) _box.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:_box.bounds cornerRadius:10].CGPath;
    for (CALayer *l in _box.layer.sublayers) {
        if ([l.name isEqualToString:@"bg"]) l.frame = _box.bounds;
        if ([l.name isEqualToString:@"gloss"]) l.frame = CGRectMake(0, 0, w, 40);
    }
    _title.frame = CGRectMake(10, 8, w - 20, 26);
    CGFloat half = floor((w - 30) / 2);
    _cancel.frame = CGRectMake(10, h - 54, half, 44);
    _code.frame = CGRectMake(20 + half, h - 54, w - 30 - half, 44);
    _web.frame = CGRectMake(10, 42, w - 20, h - 42 - 62);
}

- (void)keyboardWillShow:(NSNotification *)n {
    CGRect kb = (&UIKeyboardFrameEndUserInfoKey ? [[n userInfo][UIKeyboardFrameEndUserInfoKey] CGRectValue] : [[n userInfo][UIKeyboardBoundsUserInfoKey] CGRectValue]);
    kb = [_overlay convertRect:[_overlay.window convertRect:kb fromWindow:nil] fromView:nil];
    _kbTop = kb.origin.y;
    [UIView animateWithDuration:0.25 animations:^{ [self layout]; }];
}
- (void)keyboardWillHide:(NSNotification *)n {
    _kbTop = 0;
    [UIView animateWithDuration:0.25 animations:^{ [self layout]; }];
}

- (void)close {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    _web.delegate = nil; [_web stopLoading];
    [_web endEditing:YES];
    [UIView animateWithDuration:0.2 animations:^{ _overlay.alpha = 0; } completion:^(BOOL f) {
        [_overlay removeFromSuperview];
        if (sTRCAlert == self) { sTRCAlert = nil; [self autorelease]; }
    }];
}

- (void)codeTapped {
    NSLog(@"[TubeReplacerClassic] sign-in popup: switching to the code sign-in");
    _finished = YES;
    [self close];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ TRCPresentSignInAttempt(0); });
}

- (void)cancelTapped {
    if (!_finished) NSLog(@"[TubeReplacerClassic] sign-in popup cancelled");
    _finished = YES;
    [self close];
}

// Google is done when it sends the browser back to YouTube with the account's cookies set
- (BOOL)tryFinish {
    if (_finished) return YES;
    NSMutableDictionary *jar = [NSMutableDictionary dictionary];
    for (NSHTTPCookie *ck in [[NSHTTPCookieStorage sharedHTTPCookieStorage] cookiesForURL:[NSURL URLWithString:@"https://www.youtube.com/"]])
        if ([[ck value] length]) jar[[ck name]] = [ck value];
    if (![jar[@"SAPISID"] length] || ![jar[@"SID"] length]) return NO;
    _finished = YES;
    _web.delegate = nil; [_web stopLoading];
    NSMutableDictionary *t = [NSMutableDictionary dictionary];
    t[@"cookies"] = jar;
    TRCStoreTokens(t);
    NSLog(@"[TubeReplacerClassic] signed in through Google's web sign-in (%lu youtube.com cookies)", (unsigned long)[jar count]);
    [self retain];
    TRCFetchAccountName(^(NSString *name) {
        if ([name length]) { NSMutableDictionary *t2 = TRCLoadTokens(); t2[@"name"] = name; TRCStoreTokens(t2); }
        NSLog(@"[TubeReplacerClassic] signed-in account: %@", name ?: @"(name unknown)");
        TRCApplySignedInState();
        [self close];
        [self release];
    });
    return YES;
}

- (BOOL)webView:(UIWebView *)w shouldStartLoadWithRequest:(NSURLRequest *)request navigationType:(UIWebViewNavigationType)type {
    NSURL *u = [request URL];
    NSString *host = [[u host] lowercaseString] ?: @"";
    NSLog(@"[TubeReplacerClassic] sign-in popup: %@%@", host, [u path]);
    // the optional face verification step does not work on old WebKit: skip to where it returns to
    if ([host isEqualToString:@"myaccount.google.com"] && [[u path] isEqualToString:@"/verification/selfie/precollection"]) {
        for (NSString *param in [[u query] componentsSeparatedByString:@"&"]) {
            if (![param hasPrefix:@"return"]) continue;
            NSArray *kv = [param componentsSeparatedByString:@"="];
            if ([kv count] < 2) continue;
            NSString *dest = [[kv[1] stringByReplacingOccurrencesOfString:@"+" withString:@" "] stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding];
            if ([dest length]) { [w loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:dest]]]; return NO; }
        }
    }
    // back on YouTube after the sign-in (the continue page): the cookies are set
    if ([host hasSuffix:@"youtube.com"] && ![host hasPrefix:@"accounts."] && [self tryFinish]) return NO;
    return YES;
}

- (void)webViewDidStartLoad:(UIWebView *)w {
    // the polyfills the Google sign-in page needs on old WebKit (shared with the YouTube app's sign-in)
    NSString *js = [NSString stringWithContentsOfFile:@"/Library/Application Support/TubeReplacer/signin_inject.js" encoding:NSUTF8StringEncoding error:nil];
    if (js) [w stringByEvaluatingJavaScriptFromString:js];
    if ([[[UIDevice currentDevice] systemVersion] floatValue] < 6.0) {
        NSString *js5 = [NSString stringWithContentsOfFile:@"/Library/Application Support/TubeReplacer/ios5signin_inject.js" encoding:NSUTF8StringEncoding error:nil];
        if (js5) [w stringByEvaluatingJavaScriptFromString:js5];
    }
}

- (void)webViewDidFinishLoad:(UIWebView *)w {
    // Google's page is laid out for the screen width; the popup is narrower: lay it out for the popup instead
    [w stringByEvaluatingJavaScriptFromString:[NSString stringWithFormat:
        @"(function(){var m=document.querySelector('meta[name=viewport]');if(!m){m=document.createElement('meta');m.name='viewport';(document.head||document.documentElement).appendChild(m);}"
         "m.content='width=%d, initial-scale=1.0, maximum-scale=1.0, user-scalable=no';})()", (int)w.bounds.size.width]];
    NSString *host = [[[[w request] URL] host] lowercaseString];
    if ([host hasSuffix:@"youtube.com"] && ![host hasPrefix:@"accounts."]) [self tryFinish];
}

- (void)webView:(UIWebView *)w didFailLoadWithError:(NSError *)error {
    if ([error code] != NSURLErrorCancelled) NSLog(@"[TubeReplacerClassic] sign-in popup: page failed %@", error);
}

@end

void TRCPresentSignIn(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (sTRCAlert) return;
        // iOS 7 and later draw their own alerts (no room for a page inside): the sheet there
        if ([[[UIDevice currentDevice] systemVersion] floatValue] >= 7.0) { TRCPresentSignInAttempt(0); return; }
        // iPad: the code sign-in (enter the code at google.com/device on any phone or computer) in a form sheet; Google's
        // sign-in page no longer works in iOS 6's web view
        if ([[UIDevice currentDevice] respondsToSelector:@selector(userInterfaceIdiom)] && [[UIDevice currentDevice] userInterfaceIdiom] == UIUserInterfaceIdiomPad) {
            NSLog(@"[TubeReplacerClassic] iPad: presenting the code sign-in");
            TRCPresentSignInAttempt(0); return;
        }
        NSLog(@"[TubeReplacerClassic] presenting the YouTube Password sign-in popup");
        sTRCAlert = [[TRCSignInAlert alloc] init];
        [sTRCAlert show];
    });
}
