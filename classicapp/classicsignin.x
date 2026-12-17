// signin.x
// TubeReplacer - classic YouTube sign-in hooks
//
// Replaces the dead username/password (ClientLogin) dialog with the web-view popup
// from classicauth.m, and keeps YTAccountAuthenticator in the signed-in state using
// the stored OAuth tokens.

#import <Foundation/Foundation.h>
#import "trlog.h"
#import <UIKit/UIKit.h>
#import "classicauth.h"

@interface YTAccountAuthenticator : NSObject
+ (id)sharedAuthenticator;
- (BOOL)loadStoredCredentials;
- (BOOL)cachedCredentialsValid;
- (BOOL)readyToRequestToken;
- (BOOL)_isTokenExpired:(id)date;
- (id)tokenForCurrentAccount;
- (void)validateAccount:(id)account password:(id)password;
@end

@interface YTAuthenticator : NSObject
- (BOOL)isAccountAuthenticated;
- (BOOL)cachedCredentialsValid;
@end

@interface YTSignInOutController : NSObject
- (void)_displayLoginDialog;
- (void)authenticatorNeedsAccountAndPassword:(id)authenticator;
- (void)signOut;
@end

@interface YTController : NSObject
- (void)authenticatorNeedsAccountAndPassword:(id)authenticator;
@end

@interface YTApplication : NSObject
- (void)applicationDidBecomeActive:(id)application;
@end

// The classic app's own "Sign In" dialog is replaced by the popup.
%hook YTSignInOutController

- (void)_displayLoginDialog {
    NSLog(@"[TubeReplacerClassic] sign-in: _displayLoginDialog");
    TRCPresentSignIn();
}

// the Sign In button paths that never reach _displayLoginDialog on some versions
- (void)_signIn {
    NSLog(@"[TubeReplacerClassic] sign-in: _signIn (signed in=%d)", TRCSignedIn());
    if (TRCSignedIn()) { TRCApplySignedInState(); return; }
    TRCPresentSignIn();
}

- (void)signInPressed {
    NSLog(@"[TubeReplacerClassic] sign-in: signInPressed (signed in=%d)", TRCSignedIn());
    if (TRCSignedIn()) { %orig; return; }
    TRCPresentSignIn();
}

- (void)_signInOutPressed {
    NSLog(@"[TubeReplacerClassic] sign-in: _signInOutPressed (signed in=%d)", TRCSignedIn());
    if (TRCSignedIn()) { %orig; return; }
    TRCPresentSignIn();
}

- (void)_loginPopup {
    NSLog(@"[TubeReplacerClassic] sign-in: _loginPopup");
    TRCPresentSignIn();
}

- (void)authenticatorNeedsAccountAndPassword:(id)authenticator {
    NSLog(@"[TubeReplacerClassic] sign-in: authenticatorNeedsAccountAndPassword (signed in=%d)", TRCSignedIn());
    if (TRCSignedIn()) TRCApplySignedInState(); else TRCPresentSignIn();
}

// Signing out in the app also forgets our tokens.
- (void)signOut {
    NSLog(@"[TubeReplacerClassic] sign-out: signOut");
    TRCSignOut();
    %orig;
}

%end

// The iPad app (1.0 on iPad) has its own Sign In button on YTContentView: it flipped to "Sign Out" without asking for
// an account, because these never reached YTSignInOutController's hooks
%hook YTContentView

- (void)_signIn {
    // signed in: hand the account to the app once. Handing it over posts the "did authenticate" notification, and the iPad
    // app answers that with _signIn again: without this guard that went round ~170 times a second until the stack ran out
    // (Favorites crash, issue #8).
    static NSTimeInterval lastApply = 0;
    static int logged = 0;
    if (logged++ < 6) NSLog(@"[TubeReplacerClassic] sign-in: YTContentView _signIn (signed in=%d)", TRCSignedIn());
    if (TRCSignedIn()) {
        NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
        if (gTRCApplyingState || now - lastApply < 3) return;
        lastApply = now;
        TRCApplySignedInState();
        return;
    }
    TRCPresentSignIn();
}

- (void)_signInOutPressed {
    NSLog(@"[TubeReplacerClassic] sign-in: YTContentView _signInOutPressed (signed in=%d)", TRCSignedIn());
    if (TRCSignedIn()) { %orig; return; }
    TRCPresentSignIn();
}

- (void)_signOut {
    NSLog(@"[TubeReplacerClassic] sign-out: YTContentView _signOut");
    TRCSignOut();
    %orig;
}

- (void)_didAuthenticateAccount:(id)account {
    static int logged = 0;
    if (logged++ < 6) NSLog(@"[TubeReplacerClassic] sign-in: YTContentView _didAuthenticateAccount: %@ (signed in=%d)", account, TRCSignedIn());
    %orig;
}

%end

%hook YTController

- (void)authenticatorNeedsAccountAndPassword:(id)authenticator {
    NSLog(@"[TubeReplacerClassic] sign-in: authenticatorNeedsAccountAndPassword (signed in=%d)", TRCSignedIn());
    if (TRCSignedIn()) TRCApplySignedInState(); else TRCPresentSignIn();
}

%end

%hook YTAccountAuthenticator

// Signing out in the app clears the account it holds: forget the saved sign-in too, or the next launch signs straight
// back in from it (the Sign Out button does not always pass through -[YTSignInOutController signOut])
static void TRCAppClearedAccount(NSString *how) {
    if (gTRCApplyingState || !TRCSignedIn()) return;
    NSLog(@"[TubeReplacerClassic] sign-out: the app cleared its account (%@), forgetting the saved sign-in", how);
    TRCSignOut();
}
// only a clear of an account the app actually held counts (not the setters run while it starts up)
- (void)setAccount:(id)a {
    if (!a && [self respondsToSelector:@selector(account)] && [self performSelector:@selector(account)]) TRCAppClearedAccount(@"account");
    %orig;
}
- (void)setAccountToken:(id)t {
    if (!t && [self respondsToSelector:@selector(accountToken)] && [self performSelector:@selector(accountToken)]) TRCAppClearedAccount(@"token");
    %orig;
}
- (void)signOut { TRCAppClearedAccount(@"signOut"); %orig; }
- (void)clearAccount { TRCAppClearedAccount(@"clearAccount"); %orig; }
- (void)clearCredentials { TRCAppClearedAccount(@"clearCredentials"); %orig; }
- (void)clearStoredCredentials { TRCAppClearedAccount(@"clearStoredCredentials"); %orig; }
- (void)removeStoredCredentials { TRCAppClearedAccount(@"removeStoredCredentials"); %orig; }
- (void)deleteStoredCredentials { TRCAppClearedAccount(@"deleteStoredCredentials"); %orig; }

// With tokens stored there is nothing to re-validate against the (dead) ClientLogin server.
- (BOOL)loadStoredCredentials {
    if (TRCSignedIn()) {
        TRCApplySignedInState();
        return YES;
    }
    return %orig;
}

- (BOOL)cachedCredentialsValid { return TRCSignedIn() ? YES : %orig; }
- (BOOL)readyToRequestToken    { return TRCSignedIn() ? YES : %orig; }
- (BOOL)_isTokenExpired:(id)date { return TRCSignedIn() ? NO : %orig; }

- (id)tokenForCurrentAccount {
    if (TRCSignedIn()) {
        NSString *t = TRCValidAccessToken();
        if (t) return t;
    }
    return %orig;
}

// Anything that would try to validate a typed username/password gets the popup instead.
- (void)validateAccount:(id)account password:(id)password {
    if (TRCSignedIn()) TRCApplySignedInState(); else TRCPresentSignIn();
}

%end

%hook YTAuthenticator

- (id)authenticationDialogWithTarget:(id)t action:(SEL)a {
    NSLog(@"[TubeReplacerClassic] sign-in: authenticationDialogWithTarget (signed in=%d)", TRCSignedIn());
    if (TRCSignedIn()) return %orig;
    TRCPresentSignIn();
    return nil;
}

- (BOOL)isAccountAuthenticated { return TRCSignedIn() ? YES : %orig; }
- (BOOL)cachedCredentialsValid { return TRCSignedIn() ? YES : %orig; }

%end

// Restore the signed-in state shortly after launch.
%hook YTApplication

- (void)applicationDidBecomeActive:(id)application {
    %orig;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (TRCSignedIn()) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                TRCApplySignedInState();
            });
        }
    });
}

%end

// Google's sign-in page in the popup: the same helpers the YouTube app's sign-in uses (its botguard frame is served
// locally, and an app-style user agent so the page treats the web view as an app's sign-in)
#import "../common/challengesolver/TRChallengeSolverPolyfillProtocol.h"
#import "../common/TRProcess.h"
%ctor {
    // iOS 7 and newer: nothing to do (the code check replaces the CoreFoundationVersion filter of 2.0.676, which kept the
    // plug-in from loading at all on some iOS 6 devices, issue #8)
    if (kCFCoreFoundationVersionNumber >= 847.20) return;
    %init;
    if (!TRIsAppProcess()) return;
    [NSURLProtocol registerClass:[TRChallengeSolverPolyfillProtocol class]];
    NSString *ua = [NSString stringWithFormat:@"%@/%@ (%@; U; CPU %@ %@ like Mac OS X; %@)",
        [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleIdentifier"],
        [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleVersion"],
        [[UIDevice currentDevice] model], [[UIDevice currentDevice] systemName],
        [[[UIDevice currentDevice] systemVersion] stringByReplacingOccurrencesOfString:@"." withString:@"_"],
        [[NSLocale currentLocale] localeIdentifier]];
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{ @"UserAgent": ua }];
}
