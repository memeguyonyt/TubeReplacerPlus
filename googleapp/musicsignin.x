// musicsignin.x
// TubeReplacer
//
// YouTube Music 1.x: the onboarding screen (YTMOnboardingViewController) is dismissed and the home feed loaded by
// -[YTMNavigation didAuthenticate], which runs from -userDidChange once the app's user controllers report the new identity.
// Those controllers wait on the old account services, so after a successful sign-in the onboarding screen stays up
// ("Signed in as" shows, then nothing). When the sign-in succeeds, finish it the same way the app does.

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include "general.h" // NSLog -> TubeReplacer.log (without it these lines only went to the system log)

static __unsafe_unretained id gTRMusicNav = nil;

static BOOL TRMusicOnboardingUp(id nav) {
    @try {
        UIViewController *root = [nav respondsToSelector:@selector(rootViewController)] ? [nav performSelector:@selector(rootViewController)] : nil;
        UIViewController *top = [[[UIApplication sharedApplication] keyWindow] rootViewController];
        for (UIViewController *vc in @[root ?: (id)[NSNull null], top ?: (id)[NSNull null]]) {
            if (![vc isKindOfClass:[UIViewController class]]) continue;
            UIViewController *p = vc.presentedViewController;
            while (p) { if ([p isKindOfClass:NSClassFromString(@"YTMOnboardingViewController")]) return YES; p = p.presentedViewController; }
        }
    } @catch (NSException *e) {}
    return NO;
}

static void TRMusicFinishSignIn(NSString *why) {
    id nav = gTRMusicNav;
    if (!nav || ![nav respondsToSelector:@selector(didAuthenticate)]) { NSLog(@"[TubeReplacer] music sign-in: %@, no navigation to finish it", why); return; }
    if (!TRMusicOnboardingUp(nav)) { NSLog(@"[TubeReplacer] music sign-in: %@, onboarding already gone", why); return; }
    NSLog(@"[TubeReplacer] music sign-in: %@, leaving the onboarding screen for the home feed", why);
    @try { [nav performSelector:@selector(didAuthenticate)]; } @catch (NSException *e) { NSLog(@"[TubeReplacer] music sign-in: didAuthenticate threw %@", e); }
}

%group MusicSignIn
%hook YTMNavigation
- (void)load { gTRMusicNav = self; %orig; }
- (void)userDidChange { gTRMusicNav = self; NSLog(@"[TubeReplacer] music sign-in: userDidChange"); %orig; }
- (void)didAuthenticate { gTRMusicNav = self; NSLog(@"[TubeReplacer] music sign-in: didAuthenticate"); %orig; }
%end

%hook YTIdentityController
- (void)requestSignInWithSuccessBlock:(id)success errorBlock:(id)error cancelBlock:(id)cancel {
    void (^ok)(id) = [[success copy] autorelease];
    void (^wrapped)(id) = ^(id identity) {
        NSLog(@"[TubeReplacer] music sign-in: success (%@)", identity);
        if (ok) ok(identity);
        // give the app's own path a moment; if the onboarding screen is still up, finish it
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ TRMusicFinishSignIn(@"signed in"); });
    };
    %orig([[wrapped copy] autorelease], error, cancel);
}
%end
%end

// YouTube Music 2.x: picking an account writes a consent "audit record", and Google's uploader for those (ARIUploader, queue
// com.google.ARIUploader) then closes file descriptor 0, which iOS kills the app for (EXC_GUARD, GUARD_TYPE_FD). The records
// only go to Google's consent-audit service: never upload them.
%group MusicNoAuditUpload
%hook ARIUploader
- (void)uploadWithMinimumIntervalSeconds:(double)s { NSLog(@"[TubeReplacer] music: audit record upload skipped"); }
- (void)uploadNext {}
- (void)finishUpload { NSLog(@"[TubeReplacer] music: audit record upload finish skipped"); }
- (void)handleResponse:(id)r {}
- (void)schedulePeriodicAutoUpload {}
- (void)scheduleDidEnterBackgroundUpload {}
- (void)scheduleWillEnterForegroundUpload {}
- (void)applicationDidEnterBackground {}
- (void)applicationWillEnterForeground {}
%end
%end

// The app's own crash handler takes crashes before iOS can write a report ("no crash log"): write the exception and its
// stack to TubeReplacer.log first, then hand it on.
static NSUncaughtExceptionHandler *gTRPrevExceptionHandler = NULL;
static void TRLogUncaught(NSException *e) {
    @try {
        NSLog(@"[TubeReplacer] CRASH: uncaught %@: %@\n%@", [e name], [e reason], [[e callStackSymbols] componentsJoinedByString:@"\n"]);
        TRLogFlushNow();
    } @catch (NSException *x) {}
    if (gTRPrevExceptionHandler) gTRPrevExceptionHandler(e);
}
static void TRInstallCrashLogger(void) {
    NSUncaughtExceptionHandler *cur = NSGetUncaughtExceptionHandler();
    if (cur == TRLogUncaught) return;
    gTRPrevExceptionHandler = cur;
    NSSetUncaughtExceptionHandler(TRLogUncaught);
}

%ctor {
    if (![[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.google.ios.youtubemusic"]) return;
    // the app installs its crash handler during launch: chain in after it (and once more a little later)
    dispatch_async(dispatch_get_main_queue(), ^{ TRInstallCrashLogger(); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ TRInstallCrashLogger(); });
    Class ari = NSClassFromString(@"ARIUploader");
    if (ari && [ari instancesRespondToSelector:@selector(uploadNext)] && [ari instancesRespondToSelector:@selector(uploadWithMinimumIntervalSeconds:)] && [ari instancesRespondToSelector:@selector(finishUpload)]
        && [ari instancesRespondToSelector:@selector(handleResponse:)]
        && [ari instancesRespondToSelector:@selector(schedulePeriodicAutoUpload)] && [ari instancesRespondToSelector:@selector(applicationDidEnterBackground)]
        && [ari instancesRespondToSelector:@selector(applicationWillEnterForeground)] && [ari instancesRespondToSelector:@selector(scheduleDidEnterBackgroundUpload)]
        && [ari instancesRespondToSelector:@selector(scheduleWillEnterForegroundUpload)]) { %init(MusicNoAuditUpload); NSLog(@"[TubeReplacer] music: audit record uploads off"); }
    else NSLog(@"[TubeReplacer] music: no audit record uploader in this version (%@)", ari ? @"different methods" : @"no ARIUploader");
    if (NSClassFromString(@"YTMNavigation") && [NSClassFromString(@"YTMNavigation") instancesRespondToSelector:@selector(didAuthenticate)]
        && [NSClassFromString(@"YTIdentityController") instancesRespondToSelector:@selector(requestSignInWithSuccessBlock:errorBlock:cancelBlock:)]) {
        %init(MusicSignIn);
    }
}
