// clientconfig.x
// TubeReplacer
//
// YouTube 2.1.0+ ships two parallel implementations of several screens:
//   - the legacy GData-style path (YTGDataService / YTGDataRequestFactory),
//     which TubeReplacer translates to InnerTube, and
//   - a newer "Apiary"/InnerTube-protobuf path (YTSearchService, YTGuideService,
//     YTWatchNextService, ...), which talks to the long-dead Google backend and
//     which TubeReplacer does not translate.
//
// Which path is used is decided at runtime from the server-provided
// YTClientConfiguration (use_innertube_*_probability etc). With the original
// servers gone the app lands on the dead path: the Guide never loads and search
// returns nothing.  We force every one of those switches to the legacy path.

#include <Foundation/Foundation.h>
#include "general.h"

// Where the legacy screens exist (<= 2.2.0) the app is pushed back onto them (YES would pick
// the dead Apiary path there). Where they don't (2.3.1+) the app is pushed onto the InnerTube
// screens, which innertube.x serves.
static BOOL TRInnerTubeScreens(void) { return legacyScreensAvailable() ? NO : YES; }

@interface YTClientConfiguration : NSObject
@end

@interface YTSettings : NSObject
@end

%hook YTClientConfiguration

- (BOOL)useInnerTubeSearch { NSLog(@"[TubeReplacer] config useInnerTubeSearch -> %d", TRInnerTubeScreens()); return TRInnerTubeScreens(); }
- (BOOL)useInnerTubeWatchNext { return TRInnerTubeScreens(); }
- (BOOL)valueForUseInnerTubeGuideWithDefaultValue:(BOOL)defaultValue { return TRInnerTubeScreens(); }
- (BOOL)valueForUseApiaryWhatToWatchWithDefaultValue:(BOOL)defaultValue { return TRInnerTubeScreens(); }

%end

%hook YTSettings

- (BOOL)useInnerTubeGuide { return TRInnerTubeScreens(); }
- (BOOL)useInnerTubeGuideWithClientConfiguration:(id)configuration { return TRInnerTubeScreens(); }
- (BOOL)useInnerTubeSearch { NSLog(@"[TubeReplacer] settings useInnerTubeSearch -> %d", TRInnerTubeScreens()); return TRInnerTubeScreens(); }
- (BOOL)useInnerTubeSearchWithClientConfiguration:(id)configuration { return TRInnerTubeScreens(); }
- (BOOL)useInnerTubeWatchNext { return TRInnerTubeScreens(); }
- (BOOL)useInnerTubeWatchNextWithClientConfiguration:(id)configuration { return TRInnerTubeScreens(); }
- (BOOL)useApiaryWhatToWatch { return TRInnerTubeScreens(); }
- (BOOL)useApiaryWhatToWatchWithClientConfiguration:(id)configuration { return TRInnerTubeScreens(); }

%end

// Diagnostics for search on 2.x: which classes/selectors the app has for it, and what the switches answer.
#import <objc/runtime.h>
static void TRDumpSearchClasses(void) {
    unsigned n = 0; Class *all = objc_copyClassList(&n);
    for (unsigned i = 0; i < n; i++) {
        NSString *cn = NSStringFromClass(all[i]);
        if (![cn hasPrefix:@"YT"] || ([cn rangeOfString:@"Search" options:NSCaseInsensitiveSearch].location == NSNotFound)) continue;
        NSMutableString *m = [NSMutableString string];
        unsigned c = 0; Method *ms = class_copyMethodList(all[i], &c);
        for (unsigned j = 0; j < c && j < 60; j++) [m appendFormat:@"%@ ", NSStringFromSelector(method_getName(ms[j]))];
        free(ms);
        unsigned cc = 0; Method *cms = class_copyMethodList(object_getClass(all[i]), &cc);
        NSMutableString *k = [NSMutableString string];
        for (unsigned j = 0; j < cc && j < 30; j++) [k appendFormat:@"%@ ", NSStringFromSelector(method_getName(cms[j]))];
        free(cms);
        NSLog(@"[TubeReplacer] search class %@ : -[%@] +[%@]", cn, m, k);
    }
    free(all);
    Class cc = NSClassFromString(@"YTClientConfiguration");
    NSLog(@"[TubeReplacer] search switches: legacyScreens=%d useInnerTubeSearch(config)=%d", legacyScreensAvailable(), cc && class_getInstanceMethod(cc, @selector(useInnerTubeSearch)) ? 1 : 0);
}
__attribute__((constructor)) static void TRSearchDiagInit(void) {
    if (majorVersion() != 2) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 12 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ TRDumpSearchClasses(); });
}

// search diagnostics (2.x): does the app get as far as the service, and does the bridge answer it?
%hook YTSearchController
- (void)submitQuery:(id)q { NSLog(@"[TubeReplacer] search: submitQuery %@", q); %orig; }
- (void)performSearch:(id)q { NSLog(@"[TubeReplacer] search: performSearch %@", q); %orig; }
%end

%hook YTSearchService
- (void)makeRequest:(id)request refresh:(BOOL)refresh responseBlock:(id)rb errorBlock:(id)eb {
    NSLog(@"[TubeReplacer] search: service makeRequest %@ refresh=%d", request, refresh);
    id rb2 = rb ? [[rb copy] autorelease] : nil, eb2 = eb ? [[eb copy] autorelease] : nil;
    %orig(request, refresh, ^(id r) { NSLog(@"[TubeReplacer] search: response %@", r ? NSStringFromClass([r class]) : @"nil"); if (rb2) ((void (^)(id))rb2)(r); },
                          ^(id e) { NSLog(@"[TubeReplacer] search: error %@", e); if (eb2) ((void (^)(id))eb2)(e); });
}
%end

// 18.x / 19.x: YouTube tells apps this old to update and blocks them. Turn the upgrade check off
// (config flags, the dialog, the background worker) and report a current app version on the
// requests that still reach YouTube directly, so the server does not ask for an update.
static NSString *const kTRSpoofedAppVersion = @"20.45.5";
%group UpgradeBypass
%hook YTGlobalConfig
- (BOOL)shouldShowUpgradeDialog { return NO; }
- (BOOL)shouldShowUpgrade { return NO; }
- (BOOL)shouldForceUpgrade { return NO; }
- (BOOL)shouldBlockUpgradeDialog { return YES; }
- (id)upgradeDialog { return nil; }
%end
%hook YTUpgradeController
- (void)showUpgradeDialog { NSLog(@"[TubeReplacer] upgrade: dialog suppressed"); }
- (void)showOldUpgradeDialog { NSLog(@"[TubeReplacer] upgrade: old dialog suppressed"); }
%end
%hook YTUpgradeWorker
- (BOOL)isTimeForUpgradeCheck { return NO; }
- (void)setForceCheck:(BOOL)f { %orig(NO); }
- (void)startWorkWithCompletionBlock:(id)completion errorBlock:(id)errorBlock { NSLog(@"[TubeReplacer] upgrade: check skipped"); }
%end
%end
%group VersionSpoof
%hook YTVersionUtils
+ (NSString *)appVersion { return kTRSpoofedAppVersion; }
+ (NSString *)appVersionLong { return kTRSpoofedAppVersion; }
%end
%end

#import <objc/runtime.h>
static BOOL TRYesIMP(id self, SEL _cmd) { return YES; }
// 18.x / 19.x: the "You" tab (the account picture in place of Library) is a client-side switch
%group YouTab
%hook YTColdConfig
- (BOOL)mainAppCoreClientEnableClientYouTab { return YES; }
- (BOOL)mainAppCoreClientEnableClientYouTabTablet { return YES; }
%end
%end

%ctor {
    %init; // the file's other hooks (an explicit %ctor replaces the generated one)
    if ([NSClassFromString(@"YTColdConfig") instancesRespondToSelector:@selector(mainAppCoreClientEnableClientYouTab)]
        && [NSClassFromString(@"YTColdConfig") instancesRespondToSelector:@selector(mainAppCoreClientEnableClientYouTabTablet)]) {
        %init(YouTab);
        NSLog(@"[TubeReplacer] You tab on");
    } else if (majorVersion() >= 18) {
        // later versions renamed the switch: turn on every "...YouTab..." BOOL switch of the cold / hot config
        int n = 0;
        for (NSString *cn in @[@"YTColdConfig", @"YTHotConfig"]) {
            Class c = NSClassFromString(cn);
            unsigned cnt = 0; Method *ms = c ? class_copyMethodList(c, &cnt) : NULL;
            for (unsigned i = 0; i < cnt; i++) {
                NSString *nm = NSStringFromSelector(method_getName(ms[i]));
                const char *te = method_getTypeEncoding(ms[i]);
                if ([nm rangeOfString:@"YouTab"].location == NSNotFound || [nm rangeOfString:@"Latency"].location != NSNotFound || [nm hasSuffix:@":"] || !te || te[0] != 'B') continue;
                method_setImplementation(ms[i], (IMP)TRYesIMP); n++;
                NSLog(@"[TubeReplacer] You tab switch %@ -[%@ %@] on", cn, cn, nm);
            }
            free(ms);
        }
        if (!n) NSLog(@"[TubeReplacer] You tab: no switch found in this version");
    }
    // 14+: the floaty bar miniplayer (the newer mini player above the tab bar), a client switch
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/Preferences/dev.preloading.tubereplacer.preferences.plist"];
    if (majorVersion() >= 14 && PreferencesBoolValue(prefs, @"FloatyMiniplayer", NO)) {
        Method m = NSClassFromString(@"YTColdConfig") ? class_getInstanceMethod(NSClassFromString(@"YTColdConfig"), NSSelectorFromString(@"isFloatyBarIntegrationEnabled")) : NULL;
        if (m) { method_setImplementation(m, (IMP)TRYesIMP); NSLog(@"[TubeReplacer] %d.x floaty bar miniplayer on", majorVersion()); }
        else NSLog(@"[TubeReplacer] floaty bar miniplayer: no switch in this version");
    }
    // the upgrade prompt and check (every version that has them); the reported version only for 17+
    if (NSClassFromString(@"YTUpgradeWorker") || NSClassFromString(@"YTUpgradeController")) %init(UpgradeBypass);
    if (majorVersion() >= 17) {
        %init(VersionSpoof);
        NSLog(@"[TubeReplacer] upgrade bypass on (app %@ reports %@)", version(), kTRSpoofedAppVersion);
    }
}
