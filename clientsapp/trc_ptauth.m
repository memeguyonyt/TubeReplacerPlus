// trc_ptauth.m - ProTube 2 signs in with AppAuth in an SFSafariViewController, which is a separate process: our network layer never sees it,
// and the OAuth client it uses no longer exists (401 deleted_client). Show the same authorization URL in an in-app web view instead, where
// TRCAuthOwns/TRCHandleAuth answer it with the regular Google web login, and hand the redirect (de.j-gessner.protube2:/signin?code=..)
// back to the app the way Safari would have.
#import "trc.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <substrate.h>
#import <UIKit/UIKit.h>

static const char kTRCSafariURL;

@interface TRCAuthWeb : UIViewController <UIWebViewDelegate>
@property (nonatomic, retain) NSURL *url;
@property (nonatomic, retain) UIWebView *web;
@property (nonatomic, assign) BOOL done;
@end

@implementation TRCAuthWeb
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Sign in";
    self.view.backgroundColor = [UIColor whiteColor];
    self.navigationItem.leftBarButtonItem = [[[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel target:self action:@selector(cancel)] autorelease];
    self.web = [[[UIWebView alloc] initWithFrame:self.view.bounds] autorelease];
    self.web.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.web.delegate = self;
    self.web.scalesPageToFit = YES;
    [self.view addSubview:self.web];
    TRCLog(@"auth: in-app sign-in -> %@", self.url);
    [self.web loadRequest:[NSURLRequest requestWithURL:self.url]];
}
- (void)cancel { self.done = YES; [self.presentingViewController dismissViewControllerAnimated:YES completion:nil]; }
- (BOOL)webView:(UIWebView *)w shouldStartLoadWithRequest:(NSURLRequest *)r navigationType:(UIWebViewNavigationType)t {
    NSURL *u = [r URL];
    NSString *s = [[u scheme] lowercaseString];
    if (!s || [s isEqualToString:@"http"] || [s isEqualToString:@"https"] || [s isEqualToString:@"about"] || [s isEqualToString:@"data"] || [s isEqualToString:@"file"]) return YES;
    if (self.done) return NO;
    self.done = YES;
    TRCLog(@"auth: sign-in redirect to the app: %@", u);
    UIApplication *app = [UIApplication sharedApplication];
    id d = app.delegate;
    [self.presentingViewController dismissViewControllerAnimated:YES completion:^{
        BOOL ok = NO;
        if ([d respondsToSelector:@selector(application:openURL:options:)]) ok = ((BOOL (*)(id, SEL, id, id, id))objc_msgSend)(d, @selector(application:openURL:options:), app, u, @{});
        else if ([d respondsToSelector:@selector(application:openURL:sourceApplication:annotation:)]) ok = ((BOOL (*)(id, SEL, id, id, id, id))objc_msgSend)(d, @selector(application:openURL:sourceApplication:annotation:), app, u, @"com.apple.mobilesafari", nil);
        else if ([d respondsToSelector:@selector(application:handleOpenURL:)]) ok = ((BOOL (*)(id, SEL, id, id))objc_msgSend)(d, @selector(application:handleOpenURL:), app, u);
        TRCLog(@"auth: app took the redirect: %d", ok);
    }];
    return NO;
}
- (void)webView:(UIWebView *)w didFailLoadWithError:(NSError *)e { TRCLog(@"auth: sign-in page failed: %@", e); }
- (void)dealloc { self.web.delegate = nil; [_url release]; [_web release]; [super dealloc]; }
@end

static BOOL TRCIsGoogleAuth(NSURL *u) {
    return [[[u host] lowercaseString] isEqualToString:@"accounts.google.com"] && [[u path] hasPrefix:@"/o/oauth2/"];
}

static id (*orig_sfInit)(id, SEL, NSURL *);
static id tr_sfInit(id self, SEL _cmd, NSURL *url) {
    id r = orig_sfInit(self, _cmd, url);
    if (r && TRCIsGoogleAuth(url)) objc_setAssociatedObject(r, &kTRCSafariURL, url, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return r;
}
static id (*orig_sfInit2)(id, SEL, NSURL *, BOOL);
static id tr_sfInit2(id self, SEL _cmd, NSURL *url, BOOL reader) {
    id r = orig_sfInit2(self, _cmd, url, reader);
    if (r && TRCIsGoogleAuth(url)) objc_setAssociatedObject(r, &kTRCSafariURL, url, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return r;
}

static void (*orig_present)(id, SEL, UIViewController *, BOOL, void (^)(void));
static void tr_present(id self, SEL _cmd, UIViewController *vc, BOOL animated, void (^completion)(void)) {
    NSURL *u = objc_getAssociatedObject(vc, &kTRCSafariURL);
    if (u) {
        TRCAuthWeb *w = [[[TRCAuthWeb alloc] init] autorelease];
        w.url = u;
        UINavigationController *n = [[[UINavigationController alloc] initWithRootViewController:w] autorelease];
        orig_present(self, _cmd, n, animated, completion);
        return;
    }
    orig_present(self, _cmd, vc, animated, completion);
}

// ProTube loads "What to watch", subscriptions, history ... by opening youtube.com/feed/<name> in a WKWebView (out of process, so nothing here can answer
// it) and scraping the old page markup (href="/watch?v=..."). Hand the web view a page in that shape, built from the signed in account's feed.
static id (*orig_wkLoad)(id, SEL, NSURLRequest *);
static id tr_wkLoad(id self, SEL _cmd, NSURLRequest *req) {
    NSURL *u = [req URL];
    NSString *host = [[u host] lowercaseString], *path = [u path] ?: @"";
    if (TRCAuthHasAccount() && ([host isEqualToString:@"www.youtube.com"] || [host isEqualToString:@"youtube.com"]) && [path hasPrefix:@"/feed/"]) {
        NSString *feed = [path substringFromIndex:6];
        NSString *what = [feed isEqualToString:@"subscriptions"] || [feed isEqualToString:@"activity"] ? @"newsubscriptionvideos"
                       : ([feed isEqualToString:@"history"] ? @"watch_history" : ([feed isEqualToString:@"likes"] ? @"likes" : @"recommendations"));
        TRCLog(@"auth: feed page %@ -> %@", feed, what);
        id web = [self retain];
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            BOOL more = NO; NSString *kind = nil;
            NSArray *items = TRCAuthFeed(what, 1, 50, &more, &kind);
            NSMutableString *h = [NSMutableString stringWithString:@"<!DOCTYPE html><html><head><title>YouTube</title></head><body><ul>"];
            NSInteger n = 0;
            for (NSDictionary *v in items) {
                NSString *vid = v[@"id"];
                if (![vid length]) continue;
                NSString *t = [[v[@"title"] ?: @"" stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"] stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"];
                [h appendFormat:@"<li class=\"feed-item-container\"><a href=\"/watch?v=%@\" title=\"%@\">%@</a></li>", vid, t, t];
                n++;
            }
            [h appendString:@"</ul></body></html>"];
            TRCLog(@"auth: feed %@ gives %ld videos", what, (long)n);
            dispatch_async(dispatch_get_main_queue(), ^{
                ((id (*)(id, SEL, NSString *, NSURL *))objc_msgSend)(web, @selector(loadHTMLString:baseURL:), h, u);
                [web release];
            });
        });
        return nil;
    }
    return orig_wkLoad(self, _cmd, req);
}

__attribute__((constructor)) static void TRCPTAuthInit(void) {
    if (![[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"de.j-gessner.protube2"]) return;
    Class sf = NSClassFromString(@"SFSafariViewController");
    if (!sf) { TRCLog(@"auth: no SFSafariViewController"); return; }
    if (class_getInstanceMethod(sf, @selector(initWithURL:))) MSHookMessageEx(sf, @selector(initWithURL:), (IMP)tr_sfInit, (IMP *)&orig_sfInit);
    if (class_getInstanceMethod(sf, @selector(initWithURL:entersReaderIfAvailable:))) MSHookMessageEx(sf, @selector(initWithURL:entersReaderIfAvailable:), (IMP)tr_sfInit2, (IMP *)&orig_sfInit2);
    MSHookMessageEx([UIViewController class], @selector(presentViewController:animated:completion:), (IMP)tr_present, (IMP *)&orig_present);
    Class wk = NSClassFromString(@"WKWebView");
    if (wk) MSHookMessageEx(wk, @selector(loadRequest:), (IMP)tr_wkLoad, (IMP *)&orig_wkLoad);
    TRCLog(@"auth: ProTube sign-in hook installed");
}
