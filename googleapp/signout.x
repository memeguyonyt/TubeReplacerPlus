// Sign-out: forget the account the tweak keeps on its own (see TRClearAccountState in innertube.x).
#import <Foundation/Foundation.h>
#include "general.h"

extern void TRClearAccountState(void);
extern void TRKeychainMirrorWipe(void);
extern BOOL gTRKCFrozen;
#import <UIKit/UIKit.h>
#import <Security/Security.h>
#import <objc/runtime.h>
#import <objc/message.h>

static id gTRSSOService = nil; // the app's SSOService (captured when it is created)
static BOOL gTRSigningOut = NO;
static id gTRSSOConfig = nil; // configuration the keychain lookups use

@interface NSObject (TRSignOut)
- (id)forgetIdentity:(id)ident revokeToken:(BOOL)revoke callback:(id)cb;
- (id)forgetIdentity:(id)ident callback:(id)cb;
@end

static int gTRSuppress = 0;
static BOOL gTRNuking = NO;
// Accounts the person removed. The app's keychain handling cannot be made to forget them reliably (they came back after a relaunch),
// so keep our own list and hide them from every identity lookup until the same account signs in again.
static NSMutableSet *gTRBlocked = nil;
static NSString *TRBlockPath(void) { return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Preferences/dev.preloading.tubereplacer.removed.plist"]; }
static NSMutableSet *TRBlockedSet(void) {
    @synchronized ([NSNumber class]) {
        if (!gTRBlocked) { NSArray *a = [NSArray arrayWithContentsOfFile:TRBlockPath()]; gTRBlocked = [[NSMutableSet alloc] initWithArray:a ?: @[]]; }
        return gTRBlocked;
    }
}
static NSString *TRIdentityKey(id i) {
    NSString *u = nil, *e = nil;
    @try { id v = [i valueForKey:@"userID"]; if ([v isKindOfClass:[NSString class]]) u = v; } @catch (NSException *x) {}
    @try { id v = [i valueForKey:@"userEmail"]; if ([v isKindOfClass:[NSString class]]) e = v; } @catch (NSException *x) {}
    if (![u length] && ![e length]) return nil;
    return [NSString stringWithFormat:@"%@|%@", u ?: @"", e ?: @""]; // both: the two accounts of one Google login can share a user id
}
static void TRSaveBlocked(void) { @synchronized ([NSNumber class]) { [[gTRBlocked allObjects] writeToFile:TRBlockPath() atomically:YES]; } }
static void TRBlockIdentity(id i) { NSString *k = TRIdentityKey(i); if (!k) return; [TRBlockedSet() addObject:k]; TRSaveBlocked(); NSLog(@"[TubeReplacer] sign-out: account hidden for good: %@", k); }
static void TRUnblockIdentity(id i) { NSString *k = TRIdentityKey(i); if (!k || ![TRBlockedSet() containsObject:k]) return; [gTRBlocked removeObject:k]; TRSaveBlocked(); NSLog(@"[TubeReplacer] sign-out: account signed in again, no longer hidden: %@", k); }
static BOOL TRIdentityBlocked(id i) { NSString *k = TRIdentityKey(i); return k && [TRBlockedSet() containsObject:k]; }
static id TRFilterIdentities(id r) {
    if (![r isKindOfClass:[NSArray class]] || ![TRBlockedSet() count]) return r;
    NSMutableArray *o = [NSMutableArray array];
    for (id i in r) { NSString *k = TRIdentityKey(i); if (k && [gTRBlocked containsObject:k]) continue; [o addObject:i]; }
    if ([o count] != [r count]) NSLog(@"[TubeReplacer] sign-out: hid %lu removed account(s) from an identity lookup", (unsigned long)([r count] - [o count]));
    return [o count] == [r count] ? r : o;
}
static NSArray *TRAllIdentities(id service) {
    for (NSString *sel in @[@"allIdentities", @"identities", @"identitiesSortedForDisplay"]) {
        if (service && [service respondsToSelector:NSSelectorFromString(sel)]) {
            @try { id r = [service performSelector:NSSelectorFromString(sel)]; if ([r isKindOfClass:[NSArray class]] && [r count]) return r; } @catch (NSException *e) {}
        }
    }
    return @[];
}
static NSString *TRIdentityLabel(id ident) {
    for (NSString *k in @[@"email", @"userEmail", @"displayName", @"fullName"]) {
        @try { id v = [ident valueForKey:k]; if ([v isKindOfClass:[NSString class]] && [v length]) return v; } @catch (NSException *e) {}
    }
    return @"Account";
}
// Removes one account from the device (what the official "remove account" does), without the token revocation request that cannot succeed here.
static void TRRemoveIdentity(id service, id ident) {
    TRBlockIdentity(ident);
    @try {
        if ([service respondsToSelector:@selector(forgetIdentity:revokeToken:callback:)]) [service forgetIdentity:ident revokeToken:NO callback:^(id e){ }];
        else if ([service respondsToSelector:@selector(forgetIdentity:callback:)]) [service forgetIdentity:ident callback:^(id e){ }];
    } @catch (NSException *e) { NSLog(@"[TubeReplacer] sign-out: forgetIdentity threw %@", e); }
    @try {
        Class kc = NSClassFromString(@"SSOKeychain");
        NSError *err = nil;
        if (kc && [kc respondsToSelector:@selector(removeIdentity:error:)]) ((BOOL (*)(id, SEL, id, NSError **))objc_msgSend)(kc, @selector(removeIdentity:error:), ident, &err);
    } @catch (NSException *e) {}
}
// >0 while one account is being removed: the app's own sign-out calls must not remove every account

static void TRNukeKeychain(void) {
    gTRNuking = YES;
    @try {
        for (id cls in @[ (id)kSecClassGenericPassword, (id)kSecClassInternetPassword ]) {
            CFTypeRef res = NULL;
            NSDictionary *q = @{ (id)kSecClass: cls, (id)kSecReturnAttributes: @YES, (id)kSecMatchLimit: (id)kSecMatchLimitAll };
            OSStatus st = SecItemCopyMatching((CFDictionaryRef)q, &res);
            NSArray *items = (st == errSecSuccess && res) ? [(id)res autorelease] : @[];
            NSLog(@"[TubeReplacer] sign-out: keychain %@ items: %lu (status %d)", cls, (unsigned long)[items count], (int)st);
            int n = 0;
            for (NSDictionary *it in items) {
                NSMutableDictionary *dq = [NSMutableDictionary dictionaryWithObject:cls forKey:(id)kSecClass];
                for (id k in @[ (id)kSecAttrService, (id)kSecAttrAccount, (id)kSecAttrAccessGroup, (id)kSecAttrServer, (id)kSecAttrLabel ]) if (it[k]) dq[k] = it[k];
                OSStatus ds = SecItemDelete((CFDictionaryRef)dq);
                if (n++ < 12) NSLog(@"[TubeReplacer] sign-out:   delete svce=%@ acct=%@ agrp=%@ -> %d", it[(id)kSecAttrService], it[(id)kSecAttrAccount], it[(id)kSecAttrAccessGroup], (int)ds);
            }
        }
    } @catch (NSException *e) { NSLog(@"[TubeReplacer] sign-out: keychain sweep threw %@", e); }
    gTRNuking = NO;
}
// Signing out of the app = removing every account from the device, so the app does not find one again at the next launch,
// then restarting the app's screens (the app does not redraw itself after a sign-out that bypassed its own account UI).
static void TRSignOutEverywhere(BOOL restart) {
    if (gTRSigningOut || gTRSuppress > 0) return;
    gTRSigningOut = YES;
    id svc = gTRSSOService;
    NSArray *all = TRAllIdentities(svc);
    if (![all count] && gTRSSOConfig) { // no service seen yet: read the accounts from the keychain
        @try { NSError *e = nil; id r = ((id (*)(id, SEL, id, NSError **))objc_msgSend)(NSClassFromString(@"SSOKeychain"), @selector(identitiesForConfiguration:error:), gTRSSOConfig, &e); if ([r isKindOfClass:[NSArray class]]) all = r; } @catch (NSException *e) {}
    }
    NSLog(@"[TubeReplacer] sign-out: service=%@ config=%@", svc ? @"yes" : @"no", gTRSSOConfig ? @"yes" : @"no");
    NSLog(@"[TubeReplacer] sign-out: removing %lu account(s) from the device", (unsigned long)[all count]);
    for (id i in all) TRRemoveIdentity(svc, i);
    TRNukeKeychain();
    // belt and braces: delete the identities from the keychain directly (forgetIdentity answers asynchronously, and the app is closed right after)
    @try {
        Class kc = NSClassFromString(@"SSOKeychain");
        for (id i in all) for (int rs = 0; rs < 2; rs++) {
            NSError *err = nil;
            if ([kc respondsToSelector:@selector(deleteIdentity:restricted:error:)]) {
                BOOL ok = ((BOOL (*)(id, SEL, id, BOOL, NSError **))objc_msgSend)(kc, @selector(deleteIdentity:restricted:error:), i, rs, &err);
                NSLog(@"[TubeReplacer] sign-out: keychain deleteIdentity(restricted=%d) -> %d %@", rs, ok, err);
            }
        }
        for (int rs = 0; rs < 2; rs++) {
            id q = rs ? (([kc respondsToSelector:@selector(queryAllMatchingRestricted:)]) ? ((id (*)(id, SEL, BOOL))objc_msgSend)(kc, @selector(queryAllMatchingRestricted:), YES) : nil)
                      : (([kc respondsToSelector:@selector(queryAllMatching)]) ? ((id (*)(id, SEL))objc_msgSend)(kc, @selector(queryAllMatching)) : nil);
            if (![q isKindOfClass:[NSDictionary class]]) continue;
            NSMutableDictionary *m = [NSMutableDictionary dictionaryWithDictionary:q];
            for (NSString *k in @[@"m_Limit", @"r_Data", @"r_Attributes", @"r_Ref", @"r_PersistentRef"]) [m removeObjectForKey:k];
            OSStatus st = SecItemDelete((CFDictionaryRef)m);
            NSLog(@"[TubeReplacer] sign-out: keychain delete-all(restricted=%d) -> %d (query keys %@)", rs, (int)st, [q allKeys]);
        }
        NSError *e2 = nil; id left = gTRSSOConfig ? ((id (*)(id, SEL, id, NSError **))objc_msgSend)(kc, @selector(identitiesForConfiguration:error:), gTRSSOConfig, &e2) : nil;
        NSLog(@"[TubeReplacer] sign-out: identities left in the keychain: %lu", (unsigned long)[left count]);
    } @catch (NSException *e) { NSLog(@"[TubeReplacer] sign-out: keychain delete threw %@", e); }
    gTRKCFrozen = YES;
    TRClearAccountState();
    TRKeychainMirrorWipe();
    @try { [[NSUserDefaults standardUserDefaults] synchronize]; } @catch (NSException *e) {}
    if (!([all count])) { gTRSigningOut = NO; gTRKCFrozen = NO; }
    if (restart && [all count]) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        NSLog(@"[TubeReplacer] sign-out: restarting the app so it shows the signed-out state");
        TRKeychainMirrorWipe();
        [[NSUserDefaults standardUserDefaults] synchronize];
        exit(0);
    });
    else { gTRSigningOut = NO; gTRKCFrozen = NO; }
}

void TRSignOutEverywhereExt(void) { dispatch_async(dispatch_get_main_queue(), ^{ NSLog(@"[TubeReplacer] sign-out: full removal requested by the clear hook"); TRSignOutEverywhere(YES); }); }

extern void TRKCClearTombstones(void);
BOOL TRRemovingNow(void) { return !gTRNuking && (gTRSuppress > 0 || gTRSigningOut); }
int TRKeepIdentityCache(void) { return gTRSuppress > 0; }

%hook SSOService
// v12 signs an account in through this method instead (writeNewlySignedInIdentity is v13): without this the account that was
// removed or signed out before stayed hidden for good and the app showed no profile picture and "Switch account"
-(BOOL)writeAndAuthorizeIdentity:(id)ident outputIdentity:(id *)out error:(NSError **)err { gTRKCFrozen = NO; TRKCClearTombstones(); TRUnblockIdentity(ident); BOOL r = %orig; if (out && *out) TRUnblockIdentity(*out); return r; }
-(void)markIdentityAsSelected:(id)ident { TRUnblockIdentity(ident); %orig; }
-(BOOL)writeNewlySignedInIdentity:(id)ident outputIdentity:(id *)out error:(NSError **)err { BOOL r = %orig; TRKCClearTombstones(); TRUnblockIdentity(ident); if (out && *out) TRUnblockIdentity(*out); return r; }
-(id)initWithConfiguration:(id)cfg { id r = %orig; if (r) gTRSSOService = r; return r; }
-(id)identities { gTRSSOService = self; return TRFilterIdentities(%orig); }
-(id)allIdentities { gTRSSOService = self; return TRFilterIdentities(%orig); }
-(id)identitiesSortedForDisplay { gTRSSOService = self; return TRFilterIdentities(%orig); }
-(id)identitiesSortedBySelectionDate { gTRSSOService = self; return TRFilterIdentities(%orig); }
-(id)identitiesSortedByCreationDate { return TRFilterIdentities(%orig); }
-(id)identitiesSortedForDefaultAccountSelection { return TRFilterIdentities(%orig); }
-(id)identitiesRequiringReauth { return TRFilterIdentities(%orig); }
-(id)identitiesWithError:(NSError **)e { return TRFilterIdentities(%orig); }
-(id)filterIdentities:(id)a { return TRFilterIdentities(%orig); }
-(id)defaultIdentity { gTRSSOService = self; id r = %orig; return (r && TRIdentityBlocked(r)) ? nil : r; }
-(id)userSelectedDefaultIdentity { id r = %orig; return (r && TRIdentityBlocked(r)) ? nil : r; }
%end

%hook YTIdentityController
-(void)signOut { %orig; NSLog(@"[TubeReplacer] sign-out: YTIdentityController signOut"); TRSignOutEverywhere(YES); }
-(void)signOutWithError:(id)error { %orig; NSLog(@"[TubeReplacer] sign-out: YTIdentityController signOut"); TRSignOutEverywhere(YES); }
%end

%hook YTDefaultIdentityStrategy
-(void)signOutWithTransaction:(id)t withError:(id)e { %orig; TRSignOutEverywhere(YES); }
%end

%hook YTInlineIdentityStrategy
-(void)signOutWithTransaction:(id)t withError:(id)e { %orig; TRSignOutEverywhere(YES); }
%end

%hook YTInlineSignInController
-(void)dismissAndSignOut { %orig; TRSignOutEverywhere(YES); }
%end

// 10.x - 13.x: the account selector's "remove / sign out" ends in SSOKeychain removeIdentity: (class method)
%hook SSOKeychain
+(id)identitiesForConfiguration:(id)cfg error:(NSError **)err { if (cfg) gTRSSOConfig = cfg; return TRFilterIdentities(%orig); }
+(id)identitiesForConfiguration:(id)cfg restricted:(BOOL)r error:(NSError **)err { if (cfg) gTRSSOConfig = cfg; return TRFilterIdentities(%orig); }
+(id)restrictedIdentitiesForConfiguration:(id)cfg error:(NSError **)err { return TRFilterIdentities(%orig); }
+(BOOL)removeIdentity:(id)ident error:(NSError **)err {
    BOOL r = %orig;
    NSLog(@"[TubeReplacer] sign-out: SSOKeychain removeIdentity -> %d", r);
    if (gTRSuppress <= 0) { TRClearAccountState(); TRKeychainMirrorWipe(); }
    return r;
}
+(BOOL)deleteIdentity:(id)ident restricted:(BOOL)restricted error:(NSError **)err {
    BOOL r = %orig;
    NSLog(@"[TubeReplacer] sign-out: SSOKeychain deleteIdentity -> %d", r);
    if (gTRSuppress <= 0) { TRClearAccountState(); TRKeychainMirrorWipe(); }
    return r;
}
%end

%hook SSOAccountSelectorViewController
-(void)removeIdentityDidConfirm:(id)x { NSLog(@"[TubeReplacer] sign-out: account removal confirmed"); %orig; }
-(void)singleAppSignOutButtonDidTap:(id)x { NSLog(@"[TubeReplacer] sign-out: sign-out button tapped"); %orig; }
%end

// 13.x: signing out / removing the account ends in SSOService forgetIdentity:revokeToken:callback:. The revocation is a request to
// Google's token server that cannot succeed for these identities, and the identity is only deleted once it answers, so the app just
// sat there, still signed in. Skip the revocation, so the app deletes the identity and answers straight away.
static void TRForgetNow(id ident, const char *why) {
    if (gTRSuppress > 0) { NSLog(@"[TubeReplacer] sign-out: %s while removing one account", why); return; }
    NSLog(@"[TubeReplacer] sign-out: %s (revocation skipped)", why);
    TRClearAccountState();
    TRKeychainMirrorWipe();
}
%hook SSOService
-(id)forgetIdentity:(id)ident callback:(id)cb { TRForgetNow(ident, "forgetIdentity"); return %orig; }
-(id)forgetIdentity:(id)ident revokeToken:(BOOL)revoke callback:(id)cb { TRForgetNow(ident, "forgetIdentity:revokeToken"); return %orig(ident, NO, cb); }
%end
%hook YTGaiaIdentityService
-(void)removeGoogleAccountFromDevice:(id)a { NSLog(@"[TubeReplacer] sign-out: removeGoogleAccountFromDevice"); %orig; TRSignOutEverywhere(YES); }
// The app signs the account out by itself when a token refresh fails (13.x does this on launch: the sign-in tokens these apps
// get are not the kind its refresh expects), which forgot the account on every relaunch. Only a sign-out the person asked
// for goes through; the requests are signed in by the tweak's own cookies anyway.
-(void)forceSignOutDueToError:(id)e googleID:(id)g {
    if (TRRemovingNow()) { NSLog(@"[TubeReplacer] sign-out: forceSignOutDueToError while signing out"); TRClearAccountState(); %orig; return; }
    NSLog(@"[TubeReplacer] sign-out: the app wanted to sign the account out after an error (%@): kept signed in", [e respondsToSelector:@selector(localizedDescription)] ? [e localizedDescription] : e);
}
-(void)accessTokenRefreshFailed:(id)note {
    static int n = 0; if (n++ < 3) NSLog(@"[TubeReplacer] sign-out: token refresh failed (ignored, kept signed in)");
}
%end
%hook YTInlineSignInController
-(void)removeAccountFromDeviceForTransaction:(id)t { NSLog(@"[TubeReplacer] sign-out: removeAccountFromDeviceForTransaction"); %orig; TRSignOutEverywhere(YES); }
%end
// Google My Account's "Remove account from this device": the app asks Google's server to remove (revoke) the account first,
// which fails for these accounts ("Unable to sign out / Server error") and leaves it on the device. Remove it locally instead.
%hook ASMRemoveAccountController
-(void)removeIdentity {
    id ident = nil, svc = nil, cb = nil;
    @try { ident = [self valueForKey:@"_identity"]; svc = [self valueForKey:@"_service"]; cb = [self valueForKey:@"_removeAccountCallback"]; } @catch (NSException *e) {}
    if (!ident) { NSLog(@"[TubeReplacer] sign-out: ASMRemoveAccountController removeIdentity (no identity, app's own)"); TRClearAccountState(); %orig; return; }
    NSLog(@"[TubeReplacer] sign-out: My Account removes %@ locally (no server request)", TRIdentityLabel(ident));
    TRRemoveIdentity(svc ?: gTRSSOService, ident);
    TRClearAccountState();
    TRKeychainMirrorWipe();
    @try { if ([self respondsToSelector:@selector(hideRemoveIdentityShield)]) [self performSelector:@selector(hideRemoveIdentityShield)]; } @catch (NSException *e) {}
    if (cb) ((void (^)(id))cb)(nil);
}
%end
%hook SSOInterfaceController
-(void)accountSelector:(id)sel removeIdentity:(id)ident callback:(id)cb { NSLog(@"[TubeReplacer] sign-out: accountSelector removeIdentity"); TRClearAccountState(); %orig; }
%end
%hook SSOAccountSelectorViewController
-(void)removeIdentity:(id)x { NSLog(@"[TubeReplacer] sign-out: removeIdentity tapped"); %orig; }
-(void)confirmRemoveIdentity:(id)x { NSLog(@"[TubeReplacer] sign-out: confirmRemoveIdentity"); %orig; }
%end
%hook SSOIdentityPrivate
-(void)revokeToken:(id)x { NSLog(@"[TubeReplacer] sign-out: revokeToken"); %orig; }
%end

// 10.x/11.x: the account switcher's sign-out row reports "switched to nobody" and the app ends up in -unAuthenticate
%hook YTUserAuthenticator
-(void)unAuthenticate { NSLog(@"[TubeReplacer] sign-out: YTUserAuthenticator unAuthenticate"); %orig; TRSignOutEverywhere(YES); }
%end

// YouTube Music / Gaming: other sign-out entry points
%hook YTMIdentityStrategy
-(void)signOutWithTransaction:(id)t withError:(id)e { NSLog(@"[TubeReplacer] sign-out: YTMIdentityStrategy"); TRClearAccountState(); %orig; }
%end
%hook YTIdentityController
-(void)forceSignOutFromError:(id)e forID:(id)i { NSLog(@"[TubeReplacer] sign-out: forceSignOut (music)"); TRClearAccountState(); %orig; }
-(void)forceSignOutFromError:(id)e { NSLog(@"[TubeReplacer] sign-out: forceSignOut (gaming)"); TRClearAccountState(); %orig; }
%end
%hook YTInlineSignInViewController
-(void)didTapSignOut { NSLog(@"[TubeReplacer] sign-out: inline sign-in sign out tapped"); TRClearAccountState(); %orig; }
%end
%hook YTGAccountView
-(void)didTapSignOut { NSLog(@"[TubeReplacer] sign-out: gaming account sign out tapped"); TRClearAccountState(); %orig; }
%end

%ctor { NSLog(@"[TubeReplacer] %s loaded (sign-out hooks)", TR_BUILD); }

// 11.x: the help / support content downloader throws on the answer of the (dead) support server and takes the app down
%hook GHKSupportContentService
-(BOOL)isValidSupportContentJson:(id)json forContentUnit:(id)unit {
    @try { return %orig; } @catch (NSException *e) { NSLog(@"[TubeReplacer] support content check threw: %@", e); return NO; }
}
%end

// 11.x - 13.x: the account selector ("Manage accounts") had no way to remove an account. Add a button for it: remove one account, or all of them.
static UIViewController *gTRRemoveVC = nil; // the screen the button belongs to
@interface TRRemoveBtnTarget : NSObject
+ (void)tap:(UIButton *)b;
@end
@implementation TRRemoveBtnTarget
+ (void)tap:(UIButton *)b {
    UIViewController *vc = gTRRemoveVC;
    if (!vc) return;
    id svc = nil; @try { svc = [vc valueForKey:@"service"]; } @catch (NSException *e) {}
    if (!svc) svc = gTRSSOService;
    NSArray *all = TRAllIdentities(svc);
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"Remove account" message:([all count] ? @"Choose the account to remove from this device." : @"No accounts on this device.") preferredStyle:UIAlertControllerStyleActionSheet];
    for (id ident in all) {
        [ac addAction:[UIAlertAction actionWithTitle:TRIdentityLabel(ident) style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            NSLog(@"[TubeReplacer] sign-out: removing one account from the selector");
            BOOL last = [all count] <= 1;
            if (last) { TRSignOutEverywhere(YES); return; }
            gTRSuppress++;
            TRRemoveIdentity(svc, ident);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ gTRSuppress--; });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                for (NSString *s in @[@"reloadOrderedIdentities", @"updateModel"]) if ([vc respondsToSelector:NSSelectorFromString(s)]) [vc performSelector:NSSelectorFromString(s)];
            });
        }]];
    }
    if ([all count] > 1)
        [ac addAction:[UIAlertAction actionWithTitle:@"Remove all accounts" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) { TRSignOutEverywhere(YES); }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    ac.popoverPresentationController.sourceView = b; ac.popoverPresentationController.sourceRect = b.bounds;
    [vc presentViewController:ac animated:YES completion:nil];
}
@end

static void TRAddRemoveButton(UIViewController *vc) {
    @try {
        UIWindow *win = vc.view.window ?: [[UIApplication sharedApplication] keyWindow];
        if (!win) return;
        gTRRemoveVC = vc;
        UIView *old = [win viewWithTag:0x7452]; if (old) [old removeFromSuperview];
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.tag = 0x7452;
        [b setTitle:@"Remove account" forState:UIControlStateNormal];
        [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont boldSystemFontOfSize:16];
        b.backgroundColor = [UIColor colorWithRed:0.8 green:0.1 blue:0.1 alpha:1];
        b.layer.cornerRadius = 8;
        CGRect wb = win.bounds; CGFloat w = MIN(wb.size.width - 32, 320), h = 44;
        b.frame = CGRectMake((wb.size.width - w) / 2, wb.size.height - h - 24, w, h);
        b.autoresizingMask = UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin;
        [b addTarget:[TRRemoveBtnTarget class] action:@selector(tap:) forControlEvents:UIControlEventTouchUpInside];
        [win addSubview:b];
        [win bringSubviewToFront:b];
    } @catch (NSException *e) {}
}
static void TRRemoveRemoveButton(void) {
    @try { UIWindow *w = [[UIApplication sharedApplication] keyWindow]; UIView *b = [w viewWithTag:0x7452]; if (b) [b removeFromSuperview]; gTRRemoveVC = nil; } @catch (NSException *e) {}
}

%hook UIViewController
-(void)viewDidAppear:(BOOL)a {
    %orig;
    NSString *n = NSStringFromClass([self class]);
    if ([n rangeOfString:@"Account"].location != NSNotFound || [n rangeOfString:@"SignIn"].location != NSNotFound || [n rangeOfString:@"Identity"].location != NSNotFound) {
        NSLog(@"[TubeReplacer] screen: %@", n);
        if ([n isEqualToString:@"YTInlineSignInViewController"] || [n isEqualToString:@"SSOAccountSelectorViewController"] || [n isEqualToString:@"SSODefaultAccountSelectorViewController"]) {
            TRAddRemoveButton(self);
            UIView *b = [self.view viewWithTag:0x7452]; if (b) [self.view bringSubviewToFront:b];
            NSLog(@"[TubeReplacer] screen: remove button %@", b ? @"added" : @"NOT added");
        }
    }
}
%end

%hook UIViewController
-(void)viewWillDisappear:(BOOL)a {
    %orig;
    if (self == gTRRemoveVC) TRRemoveRemoveButton();
}
%end
