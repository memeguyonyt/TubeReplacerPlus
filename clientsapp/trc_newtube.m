// trc_newtube.m - NewTube plays a video by clicking the play button of the (long gone) system YouTube plug-in inside its web view:
// ManagerGData -webViewDidFinishLoad: finds that UIButton and sends it TouchUpInside. There is no such button on our page, so hand the app one
// that starts the native movie player on the local stream of the video.
#import "trc.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <substrate.h>
#import <UIKit/UIKit.h>

NSString *TRCLastWatchVid = nil;

@interface TRCNTPlay : NSObject
+ (void)tap:(id)sender;
@end

@implementation TRCNTPlay
+ (void)tap:(id)sender {
    NSString *vid = TRCLastWatchVid;
    if (![vid length]) { TRCLog(@"newtube: play button without a video"); return; }
    dispatch_async(dispatch_get_main_queue(), ^{
        NSURL *u = [NSURL URLWithString:TRCRouteURL(vid)];
        TRCLog(@"newtube: native player for %@ -> %@", vid, u);
        Class mp = NSClassFromString(@"MPMoviePlayerController");
        UIWindow *w = [[UIApplication sharedApplication] keyWindow] ?: [[[UIApplication sharedApplication] windows] firstObject];
        if (!mp || !w || !u) { TRCLog(@"newtube: no player (%@ %@)", mp, w); return; }
        // not presented as a view controller (that asserts when the app is mid transition): the player's view goes straight into the window
        static id player = nil;
        if (player) { ((void (*)(id, SEL))objc_msgSend)(player, @selector(stop)); [[player view] removeFromSuperview]; [player release]; player = nil; }
        player = ((id (*)(id, SEL, NSURL *))objc_msgSend)([mp alloc], @selector(initWithContentURL:), u);
        UIView *pv = [player view];
        pv.frame = w.bounds;
        pv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [w addSubview:pv];
        [[NSNotificationCenter defaultCenter] addObserverForName:@"MPMoviePlayerPlaybackDidFinishNotification" object:player queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
            TRCLog(@"newtube: playback finished (%@)", [n userInfo]);
            [[player view] removeFromSuperview];
        }];
        [[NSNotificationCenter defaultCenter] addObserverForName:@"MPMoviePlayerDidExitFullscreenNotification" object:player queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
            ((void (*)(id, SEL))objc_msgSend)(player, @selector(stop));
            [[player view] removeFromSuperview];
        }];
        ((void (*)(id, SEL, BOOL, BOOL))objc_msgSend)(player, @selector(setFullscreen:animated:), YES, NO);
        ((void (*)(id, SEL))objc_msgSend)(player, @selector(play));
    });
}
@end

static id (*orig_findButton)(id, SEL, id);
static id tr_findButton(id self, SEL _cmd, id view) {
    id r = orig_findButton(self, _cmd, view);
    if (r || ![view isKindOfClass:[UIWebView class]] || ![TRCLastWatchVid length]) return r;
    static UIButton *btn = nil;
    if (!btn) { btn = [[UIButton buttonWithType:UIButtonTypeCustom] retain]; [btn addTarget:[TRCNTPlay class] action:@selector(tap:) forControlEvents:UIControlEventTouchUpInside]; }
    TRCLog(@"newtube: no plug-in button, giving the app ours for %@", TRCLastWatchVid);
    return btn;
}

__attribute__((constructor)) static void TRCNewTubeInit(void) {
    if (![[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.socialfire.newtube"]) return;
    Class c = NSClassFromString(@"ManagerGData");
    if (c) MSHookMessageEx(c, @selector(findButtonInView:), (IMP)tr_findButton, (IMP *)&orig_findButton);
    TRCLog(@"newtube hook %@", c ? @"installed" : @"missing");
}
