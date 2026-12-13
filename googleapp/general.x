#import <objc/message.h>
#include "appheaders.h"
#include "general.h"
#import "sys/utsname.h"
#import <objc/runtime.h>
#import "common/challengesolver/TRChallengeSolverPolyfillProtocol.h"

@interface NSURLConnection(YouTube)

+(NSString*)userAgent;
+(NSMutableURLRequest*)requestWithRequest:(NSURLRequest*)request;

@end

%hook NSURLConnection 

// so youtube is uhhhh
+(NSMutableURLRequest*)requestWithRequest:(NSURLRequest*)request
{
    NSMutableURLRequest *copy = [request mutableCopyWithZone:0];
    if ([copy valueForHTTPHeaderField:@"OV-User-Agent"]) {
        [copy setValue:[[copy valueForHTTPHeaderField:@"OV-User-Agent"] copy] forHTTPHeaderField:@"User-Agent"];
        return copy;
    } else if ([copy valueForHTTPHeaderField:@"Ov-User-Agent"]) {
        [copy setValue:[[copy valueForHTTPHeaderField:@"Ov-User-Agent"] copy] forHTTPHeaderField:@"User-Agent"];
        return copy;
    } else {
        // +userAgent only exists in some versions (11.10.9 has none): leave the header alone there
        if ([NSURLConnection respondsToSelector:@selector(userAgent)]) {
            NSString *ua = [NSURLConnection userAgent];
            if ([ua length]) [copy setValue:ua forHTTPHeaderField:@"User-Agent"];
        }
        return copy;
    }
}

+(void)sendAsynchronousRequest:(NSURLRequest*)request queue:(id)queue completionHandler:(id)completionHandler
{
    // 12.x has neither +requestWithRequest: nor +userAgent, so there is nothing to rewrite there
    if (![NSURLConnection respondsToSelector:@selector(requestWithRequest:)] || ![NSURLConnection respondsToSelector:@selector(userAgent)]) {
        %orig(request, queue, completionHandler);
        return;
    }
    %orig([[NSURLConnection requestWithRequest:request] autorelease], queue, completionHandler);
}
%end

static void analytics() {
    dispatch_queue_t queue = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0UL);
    dispatch_async(queue,^{
        // this is general analytics so I know if people actually use this, and to answer the long awaited question: do people actually use iOS 5?!??!
        NSString *versionFilePath = @"/var/mobile/Library/Preferences/.tubereplacer_lastversion.txt";

        NSError *readError = nil;
        NSString *fileContent = [NSString stringWithContentsOfFile:versionFilePath
                                                        encoding:NSUTF8StringEncoding
                                                            error:&readError];

        NSString *currentVersion = TRPackageVersion(@"dev.memeguyonyt.tubereplacerplus");
        BOOL was_updated = NO;
        if (fileContent) {
            if ([currentVersion isEqualToString:fileContent]) {
                return;
            }
            if ([currentVersion isEqualToString:@"disable"]) {
                return; // used to prevent my own device from posting useless analytics to my server
            }
            if ([currentVersion isEqualToString:@"i_can_haz_write"]) {
                was_updated = NO;
            } else {
                was_updated = YES;
            }
        } else if (readError && readError.code != NSFileReadNoSuchFileError) {
            NSLog(@"Error reading version file: %@", readError.localizedDescription);
        }

        // timebomb code, used for small beta builds released publically
        // NSDateComponents *comps = [[NSDateComponents alloc] init];
        // [comps setDay:21];
        // [comps setMonth:8];
        // [comps setYear:2026];
        // NSDate *tbDate = [[NSCalendar currentCalendar] dateFromComponents:comps];
        // if ([[NSDate date] compare:tbDate] == NSOrderedDescending) {
        //     @throw NSInternalInconsistencyException;
        //     return;
        // }

        if (!was_updated) {
            NSError *writeError = nil;
            BOOL success = [@"i_can_haz_write" writeToFile:versionFilePath
                                            atomically:NO
                                            encoding:NSUTF8StringEncoding
                                                error:&writeError];

            if (!success) {
                NSLog(@"Error testing writing to file: %@", writeError.localizedDescription);
                return;
            }

            NSString *fileContent = [NSString stringWithContentsOfFile:versionFilePath
                                                encoding:NSUTF8StringEncoding
                                                    error:&readError];

            if (![fileContent isEqualToString:@"i_can_haz_write"]) {
                NSLog(@"Error reading analytics file: %@", readError.localizedDescription);
                return;
            }
        }

        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"http://preloading.dev/tweaks/science/firstload.php"]];
        request.HTTPMethod = @"POST";
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];

        NSMutableDictionary *postDict = [[NSMutableDictionary alloc] init];

        struct utsname systemInfo;
        uname(&systemInfo);
        NSString *deviceString = [NSString stringWithCString:systemInfo.machine
                                                    encoding:NSUTF8StringEncoding];

        [postDict setValue:@"tubereplacer_google" forKey:@"name"];
        [postDict setValue:deviceString forKey:@"devicemodel"];
        [postDict setValue:[[UIDevice currentDevice] systemVersion] forKey:@"deviceversion"];
        [postDict setValue:currentVersion forKey:@"tweakversion"];
        [postDict setValue:version() forKey:@"appversion"];
        [postDict setValue:[[[NSUserDefaults standardUserDefaults] objectForKey:@"AppleLanguages"] firstObject] forKey:@"language"];
        [postDict setValue:[[NSLocale currentLocale] objectForKey:NSLocaleCountryCode] forKey:@"country"];
        [postDict setValue:@(was_updated) forKey:@"was_updated"];

        NSData *jsonData = [NSJSONSerialization dataWithJSONObject:postDict options:0 error:nil];
        request.HTTPBody = jsonData;

        NSURLResponse * response = nil;
        NSError * error = nil;
        [NSURLConnection sendSynchronousRequest:request
                                                returningResponse:&response
                                                            error:&error];
            
        if (error == nil)
        {
            NSError *writeError = nil;
            BOOL success = [currentVersion writeToFile:versionFilePath
                                            atomically:NO
                                            encoding:NSUTF8StringEncoding
                                                error:&writeError];

            if (!success) {
                NSLog(@"Error writing to file: %@", writeError.localizedDescription);
            }
        }

        
    });
}
static void compat_check() {
    // ipad ios 9+ check
	if ([[UIDevice currentDevice] userInterfaceIdiom] == UIUserInterfaceIdiomPad)
    {
        if (([version() isEqualToString:@"1.0.0"] || [version() isEqualToString:@"1.0.1"] || [version() isEqualToString:@"1.1.0"] || [version() isEqualToString:@"1.2.1"])) {
            NSString *systemVersion = [[UIDevice currentDevice] systemVersion];
            if ([systemVersion floatValue] >= 9.0) {

                UIAlertView *alert = [[UIAlertView alloc] initWithTitle:@"Compatibility Alert"
                                                        message:@"iOS 9 and above on iPad have issues when on YouTube versions 1.2.1 and below. It is highly recommended to update to YouTube 1.3.0 or above for complete functionality. See \"Known Issues\" in TubeReplacer\'s cydia description for further info. You can install newer YouTube versions through the \"Install YouTube\" section in the Cydia description."
                                                    delegate:nil
                                            cancelButtonTitle:@"OK"
                                            otherButtonTitles:nil];
                [alert show];
                [alert release];
            }
        }
    }
    if (!isSupportedVersion()) {
        UIAlertView *alert = [[UIAlertView alloc] initWithTitle:@"Compatibility Alert"
                                                message:@"YouTube versions above 2.2.0 are not supported on this version of TubeReplacer. Either check for an update to TubeReplacer, or downgrade to an earlier version of YouTube. You can install compatible YouTube versions through the \"Install YouTube\" section in the Cydia description."
                                            delegate:nil
                                    cancelButtonTitle:@"OK"
                                    otherButtonTitles:nil];
        [alert show];
        [alert release];
    }
}

%hook YTGDataService
-(YTGDataService*)initWithOperationQueue:(id)a3 HTTPFetcherService:(id)a4 deviceAuthorizer:(id)a5 userAuthenticator:(id)a6 {
    id orig = %orig();
    compat_check();
    analytics();
    if (orig) {
        objc_setAssociatedObject(orig, @"channelCache_", [[%c(YTCache) alloc] initWithExpirationInterval:1086070784 countLimit:500], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return orig;
}

// 1.1.0
-(YTGDataService*)initWithOperationQueue:(id)a3 HTTPFetcherService:(id)a4 deviceAuthorizer:(id)a5 userAuth:(id)a6 requestFactory:(id)a7 {
    id orig = %orig();
    compat_check();
    analytics();
    if (orig) {
        objc_setAssociatedObject(orig, @"channelCache_", [[%c(YTCache) alloc] initWithExpirationInterval:1086070784 countLimit:500], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return orig;
}

// 1.2.1+
-(YTGDataService*)initWithOperationQueue:(id)a3 HTTPFetcherService:(id)a4 deviceAuthorizer:(id)a5 requestFactory:(id)a7 {
    id orig = %orig();
    compat_check();
    analytics();
    if (orig) {
        id channelCache = [[%c(YTCache) alloc] initWithExpirationInterval:1086070784 countLimit:500];
        objc_setAssociatedObject(orig, @"channelCache_", channelCache, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return orig;
}

%new
-(YTCache*)channelCache {
    return objc_getAssociatedObject(self, @"channelCache_");
}

%new
- (void)cacheChannel:(YTChannel*)channel
{
//     for (id entry in [channel entries]) {
//         id video = [entry video]; 
    if (channel) {
        [[self channelCache] setObject:channel forKey:[channel channelID]];
    }

    // }
}


%end

%hook GIPSpeechController 

-(NSString*)serverURL
{
  // Google's voice search server answers only over HTTPS now ("Speech recognition not available" on the old apps);
  // 10.x and newer reach the same /m/voice-search over SSL and still work
  return @"https://www.google.com/m/voice-search";
}

// what the old speech library reports when it gives up (type / description / app code), so the failing step shows in the log
- (void)showError:(id)error {
    @try {
        int t = [error respondsToSelector:@selector(speechErrorType)] ? ((int (*)(id, SEL))objc_msgSend)(error, @selector(speechErrorType)) : -1;
        int c = [error respondsToSelector:@selector(speechApplicationErrorCode)] ? ((int (*)(id, SEL))objc_msgSend)(error, @selector(speechApplicationErrorCode)) : -1;
        id d = [error respondsToSelector:@selector(speechErrorDescription)] ? [error performSelector:@selector(speechErrorDescription)] : nil;
        NSString *kind = @"?";
        if ([NSClassFromString(@"GSKSpeechError") respondsToSelector:@selector(speechErrorForUnableToOpenSession)]) {
            id u = [NSClassFromString(@"GSKSpeechError") performSelector:@selector(speechErrorForUnableToOpenSession)];
            id n = [NSClassFromString(@"GSKSpeechError") performSelector:@selector(speechErrorForNetworkTimeout)];
            id r = [NSClassFromString(@"GSKSpeechError") performSelector:@selector(speechErrorForRecording)];
            int ut = ((int (*)(id, SEL))objc_msgSend)(u, @selector(speechErrorType)), nt = ((int (*)(id, SEL))objc_msgSend)(n, @selector(speechErrorType)), rt = ((int (*)(id, SEL))objc_msgSend)(r, @selector(speechErrorType));
            kind = t == ut ? @"unable to open session" : (t == nt ? @"network timeout" : (t == rt ? @"recording" : @"other"));
        }
        NSLog(@"[TubeReplacer] voice search error: type=%d (%@) appCode=%d description=%@ server=%@", t, kind, c, d,
              [self respondsToSelector:@selector(serverURL)] ? [self performSelector:@selector(serverURL)] : @"(built in)");
    } @catch (NSException *e) {}
    %orig;
}
    
%end

// captions: 2.3 and newer round the caption box (YTCaptionWindowView sets its layer's corner radius when made);
// 2.2 and older drew it with square corners, which is the look kept here
// 13.x+ round the line labels inside the box as well (and 13.x's box is MLCaptionWindowView): square all of them
static void TRSquareCaptions(UIView *v) {
    if ([v layer].cornerRadius != 0) [v layer].cornerRadius = 0;
    for (UIView *sv in [v subviews]) {
        if ([sv layer].cornerRadius != 0) [sv layer].cornerRadius = 0;
        for (CALayer *l in [[sv layer] sublayers]) if (l.cornerRadius != 0) l.cornerRadius = 0;
    }
    for (CALayer *l in [[v layer] sublayers]) if (l.cornerRadius != 0) l.cornerRadius = 0;
}
%hook YTCaptionWindowView
- (void)layoutSubviews { %orig; TRSquareCaptions((UIView *)self); }
%end
%hook MLCaptionWindowView
- (void)layoutSubviews { %orig; TRSquareCaptions((UIView *)self); }
%end
%hook YTCaptionLineLabel
- (void)layoutSubviews { %orig; if ([(UIView *)self layer].cornerRadius != 0) [(UIView *)self layer].cornerRadius = 0; }
%end
%hook MLCaptionLineLabel
- (void)layoutSubviews { %orig; if ([(UIView *)self layer].cornerRadius != 0) [(UIView *)self layer].cornerRadius = 0; }
%end

// 12.x and newer: the player's cog opens a sheet listing the settings ("Quality · Auto (480p)", "Captions · Off", Report,
// Watch in VR, ...) like today's app, instead of the grid of buttons drawn over the video. Each row does what the matching
// button of that grid does (the quality row opens the app's own quality list).
extern int majorVersion(void);
static UIViewController *TRSheetTopVC(void) {
    UIViewController *vc = [[[UIApplication sharedApplication] keyWindow] rootViewController];
    while ([vc presentedViewController] && ![[vc presentedViewController] isBeingDismissed]) vc = [vc presentedViewController];
    return vc;
}
static UIImage *TRSheetIcon(UIImage *img) {
    // the grid's icons are white (drawn over the video): the same shape in dark grey for the white sheet
    if (!img) return nil;
    CGSize sz = CGSizeMake(24, 24);
    UIGraphicsBeginImageContextWithOptions(sz, NO, [[UIScreen mainScreen] scale]);
    CGContextRef cx = UIGraphicsGetCurrentContext();
    CGRect r = CGRectMake(0, 0, sz.width, sz.height);
    CGContextTranslateCTM(cx, 0, sz.height); CGContextScaleCTM(cx, 1, -1);
    CGContextClipToMask(cx, r, [img CGImage]);
    [[UIColor colorWithWhite:0.38 alpha:1] setFill]; CGContextFillRect(cx, r);
    UIImage *o = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return o;
}
// a round icon with a short glyph in it, for rows the player's grid has no picture for
static UIImage *TRSheetGlyph(NSString *glyph) {
    CGSize sz = CGSizeMake(24, 24);
    UIGraphicsBeginImageContextWithOptions(sz, NO, [[UIScreen mainScreen] scale]);
    UIColor *c = [UIColor colorWithWhite:0.38 alpha:1];
    [c setStroke];
    UIBezierPath *o = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(2, 2, 20, 20)]; o.lineWidth = 2; [o stroke];
    UIFont *f = [UIFont boldSystemFontOfSize:[glyph length] > 1 ? 8 : 13];
    CGSize ts = [glyph sizeWithFont:f];
    [c setFill];
    [glyph drawAtPoint:CGPointMake((sz.width - ts.width) / 2, (sz.height - ts.height) / 2) withFont:f];
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return img;
}
// one of the app's own icons by its number (YTIIcon iconType: 80 help, 420 playback speed - the numbers 16.x's player menu uses)
static UIImage *TRSheetYTIcon(int type) {
    @try {
        Class ic = NSClassFromString(@"YTIIcon");
        if (![ic instancesRespondToSelector:@selector(iconImageWithColor:)]) return nil;
        id icon = [[[ic alloc] init] autorelease];
        ((void (*)(id, SEL, int))objc_msgSend)(icon, @selector(setIconType:), type);
        UIImage *img = ((UIImage *(*)(id, SEL, id))objc_msgSend)(icon, @selector(iconImageWithColor:), [UIColor colorWithWhite:0.38 alpha:1]);
        return [img isKindOfClass:[UIImage class]] && img.size.width > 0 ? img : nil;
    } @catch (NSException *e) {}
    return nil;
}
// 15.46 and newer: the outlined icon set (-[YTIIcon newIconImageWithColor:], 16.x+), picked by icon name
static BOOL TRSheetOutlined(void) {
    int maj = majorVersion(); if (maj >= 16) return YES; if (maj < 15) return NO;
    NSArray *p = [version() componentsSeparatedByString:@"."];
    return [p count] > 1 && [p[1] intValue] >= 46;
}
static UIImage *TRSheetOutlinedIcon(NSArray *names) {
    if (!TRSheetOutlined()) return nil;
    @try {
        Class ic = NSClassFromString(@"YTIIcon");
        id desc = [ic respondsToSelector:@selector(descriptor)] ? [ic performSelector:@selector(descriptor)] : nil;
        id fld = [desc respondsToSelector:@selector(fieldWithName:)] ? [desc performSelector:@selector(fieldWithName:) withObject:@"iconType"] : nil;
        id ed = [fld respondsToSelector:@selector(enumDescriptor)] ? [fld performSelector:@selector(enumDescriptor)] : nil;
        if (!ed) return nil;
        unsigned cnt = [ed respondsToSelector:@selector(enumNameCount)] ? ((unsigned (*)(id, SEL))objc_msgSend)(ed, @selector(enumNameCount)) : 0;
        for (NSString *cand in names) {
            NSMutableString *camel = [NSMutableString string];
            for (NSString *w in [[cand lowercaseString] componentsSeparatedByString:@"_"]) if ([w length]) [camel appendString:[w capitalizedString]];
            for (unsigned i = 0; i < cnt; i++) {
                NSString *nm = ((id (*)(id, SEL, unsigned))objc_msgSend)(ed, @selector(getEnumNameForIndex:), i);
                if (![nm hasSuffix:[@"_" stringByAppendingString:camel]] && ![nm hasSuffix:[@"_" stringByAppendingString:cand]]) continue;
                int type = 0;
                if (!((BOOL (*)(id, SEL, int *, id))objc_msgSend)(ed, @selector(getValue:forEnumName:), &type, nm) || !type) continue;
                id icon = [[[ic alloc] init] autorelease];
                ((void (*)(id, SEL, int))objc_msgSend)(icon, @selector(setIconType:), type);
                UIColor *c = [UIColor colorWithWhite:0.38 alpha:1];
                UIImage *img = nil;
                if ([icon respondsToSelector:@selector(newIconImageWithColor:)]) img = ((UIImage *(*)(id, SEL, id))objc_msgSend)(icon, @selector(newIconImageWithColor:), c);
                if (![img isKindOfClass:[UIImage class]] || img.size.width <= 0) img = [icon respondsToSelector:@selector(iconImageWithColor:)] ? ((UIImage *(*)(id, SEL, id))objc_msgSend)(icon, @selector(iconImageWithColor:), c) : nil;
                if ([img isKindOfClass:[UIImage class]] && img.size.width > 0) { NSLog(@"[TubeReplacer] player sheet icon %@ -> %@ (%d)", cand, nm, type); return img; }
            }
        }
    } @catch (NSException *e) {}
    return nil;
}
static UIImage *TRSheetButtonImage(id view, NSString *ivar) {
    @try { id b = [view valueForKey:ivar]; if ([b isKindOfClass:[UIButton class]]) return TRSheetIcon([b imageForState:UIControlStateNormal]); } @catch (NSException *e) {}
    return nil;
}
static NSString *TRSheetLabel(id view, NSString *ivar) {
    @try { id l = [view valueForKey:ivar]; NSString *t = [l respondsToSelector:@selector(text)] ? [l text] : nil; return [t length] ? t : nil; } @catch (NSException *e) {}
    return nil;
}
static UIImage *TRSheetImage(id view, SEL sel) {
    if (![view respondsToSelector:sel]) return nil;
    @try {
        int layout = [view respondsToSelector:@selector(playerViewLayout)] ? ((int (*)(id, SEL))objc_msgSend)(view, @selector(playerViewLayout)) : 0;
        return TRSheetIcon(((UIImage *(*)(id, SEL, int, BOOL))objc_msgSend)(view, sel, layout, YES));
    } @catch (NSException *e) {}
    return nil;
}
static BOOL TRSheetFlag(id o, NSString *sel) {
    SEL s = NSSelectorFromString(sel);
    return [o respondsToSelector:s] && ((BOOL (*)(id, SEL))objc_msgSend)(o, s);
}

// the quality now playing, as the quality list shows it ("Auto (480p)" / "720p")
static NSString *gTRSheetQuality = nil;
%hook YTVideoQualitySwitchController
- (void)setSelectedQualityLabel:(id)label {
    %orig;
    @try {
        NSString *l = [label isKindOfClass:[NSString class]] ? label : ([label respondsToSelector:@selector(description)] ? [label description] : nil);
        BOOL autoQ = NO;
        Ivar iv = class_getInstanceVariable(object_getClass(self), "_automaticVideoQualitySelected");
        if (iv) autoQ = *(BOOL *)((uint8_t *)(void *)self + ivar_getOffset(iv));
        NSString *t = [l length] ? (autoQ && [l rangeOfString:@"Auto"].location == NSNotFound ? [NSString stringWithFormat:@"Auto (%@)", l] : l) : (autoQ ? @"Auto" : nil);
        [gTRSheetQuality release]; gTRSheetQuality = [t copy];
    } @catch (NSException *e) {}
}
%end
static UIViewController *TRSheetPlayerVC(UIViewController *vc) {
    Class pc = NSClassFromString(@"YTPlayerViewController");
    for (UIViewController *p = vc; p; p = [p parentViewController]) if (pc && [p isKindOfClass:pc]) return p;
    UIResponder *r = [vc isViewLoaded] ? [vc view] : nil;
    for (; r; r = [r nextResponder]) if (pc && [r isKindOfClass:pc]) return (UIViewController *)r;
    return nil;
}

static char kTRSheetOwnerKey;
// the player waits for the grid it thinks it opened to close (its overflowMenuWillDismiss) before it takes taps again:
// tell it when the sheet has gone, however it went (a row, a tap outside)
static void TRSheetRestore(id sheet) {
    id owner = objc_getAssociatedObject(sheet, &kTRSheetOwnerKey);
    if (!owner) return;
    objc_setAssociatedObject(sheet, &kTRSheetOwnerKey, nil, OBJC_ASSOCIATION_ASSIGN);
    [owner retain];
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            id del = [owner respondsToSelector:@selector(delegate)] ? [owner performSelector:@selector(delegate)] : nil;
            if ([del respondsToSelector:@selector(overflowMenuWillDismiss)]) [del performSelector:@selector(overflowMenuWillDismiss)];
            NSLog(@"[TubeReplacer] player sheet closed (player told: %d)", [del respondsToSelector:@selector(overflowMenuWillDismiss)]);
        } @catch (NSException *e) {}
        [owner release];
    });
}
%hook YTActionSheetController
- (void)bottomSheetControllerDidCancel:(id)c { %orig; TRSheetRestore(self); }
- (void)popoverViewControllerDidCancel:(id)c { %orig; TRSheetRestore(self); }
- (void)dismissWithAction:(id)a animated:(BOOL)anim completion:(id)done { %orig; TRSheetRestore(self); }
%end

%hook YTOverflowMenuViewController
- (void)showOverlayMenuIfNotVisible {
    Class sheetC = NSClassFromString(@"YTActionSheetController"), actC = NSClassFromString(@"YTActionSheetAction");
    if (majorVersion() < 12 || ![sheetC respondsToSelector:@selector(actionSheetController)] || ![actC respondsToSelector:@selector(actionWithTitle:iconImage:style:handler:)]) { %orig; return; }
    @try {
        id me = self;
        id ov = [self respondsToSelector:@selector(overflowMenuView)] ? [self performSelector:@selector(overflowMenuView)] : nil;
        id sheet = [sheetC performSelector:@selector(actionSheetController)];
        NSMutableArray *rows = [NSMutableArray array];
        void (^add)(NSString *, UIImage *, NSString *) = ^(NSString *title, UIImage *icon, NSString *selName) {
            SEL s = NSSelectorFromString(selName);
            if (![me respondsToSelector:s]) return;
            id act = ((id (*)(id, SEL, id, id, int, id))objc_msgSend)(actC, @selector(actionWithTitle:iconImage:style:handler:), title, icon, 0, ^(id a) {
                // after the sheet has gone (the quality row opens a sheet of its own)
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ @try { ((void (*)(id, SEL, id))objc_msgSend)(me, s, nil); } @catch (NSException *e) { NSLog(@"[TubeReplacer] player sheet: %@ failed: %@", selName, e); } });
            });
            if (act) [rows addObject:act];
        };
        if (TRSheetFlag(self, @"isVideoQualityAvailable") || TRSheetFlag(self, @"isVideoQualityEnabled")) {
            NSString *q = gTRSheetQuality ?: TRSheetLabel(ov, @"_videoQualityLabel");
            NSString *t = (q && ![[q lowercaseString] isEqualToString:@"quality"]) ? [NSString stringWithFormat:@"Quality · %@", q] : @"Quality";
            add(t, TRSheetOutlinedIcon(@[@"SETTINGS", @"GEAR"]) ?: TRSheetImage(ov, @selector(videoQualityButtonImageForLayout:available:)) ?: TRSheetButtonImage(ov, @"_videoQualityButton") ?: TRSheetGlyph(@"HD"), @"didPressVideoQuality:");
        }
        if (TRSheetFlag(self, @"areCaptionsAvailable"))
            add([NSString stringWithFormat:@"Captions · %@", TRSheetFlag(self, @"areCaptionsEnabled") ? @"On" : @"Off"],
                TRSheetOutlinedIcon(@[@"CLOSED_CAPTION", @"CAPTIONS", @"SUBTITLES"]) ?: TRSheetImage(ov, @selector(closedCaptionsOrSubtitlesButtonImageForLayout:available:)) ?: TRSheetButtonImage(ov, @"_closedCaptionsOrSubtitlesButton") ?: TRSheetGlyph(@"CC"), @"didPressClosedCaptions:");
        add(@"Report", TRSheetOutlinedIcon(@[@"FLAG", @"OUTLINED_FLAG"]) ?: TRSheetImage(ov, @selector(flagButtonImageForLayout:available:)) ?: TRSheetButtonImage(ov, @"_flagButton") ?: TRSheetGlyph(@"!"), @"didPressReportIssue:");
        // Help & feedback: YouTube's help centre (the app's own feedback panel needs Google's feedback service)
        {
            id act = ((id (*)(id, SEL, id, id, int, id))objc_msgSend)(actC, @selector(actionWithTitle:iconImage:style:handler:), @"Help & feedback", (TRSheetOutlinedIcon(@[@"HELP", @"HELP_OUTLINE", @"FEEDBACK"]) ?: TRSheetYTIcon(80) ?: TRSheetGlyph(@"?")), 0, ^(id a) {
                [[UIApplication sharedApplication] openURL:[NSURL URLWithString:@"https://support.google.com/youtube/"]];
            });
            if (act) [rows addObject:act];
        }
        // Playback speed (13.x and newer have one: the player's speed list)
        UIViewController *pvc = TRSheetPlayerVC((UIViewController *)self);
        id vs = [pvc respondsToSelector:@selector(varispeedController)] ? [pvc performSelector:@selector(varispeedController)] : nil;
        if ([vs respondsToSelector:@selector(showMenuFromView:)]) {
            NSString *cur = nil;
            @try { if ([vs respondsToSelector:@selector(selectedVarispeedLabelText)]) cur = [vs performSelector:@selector(selectedVarispeedLabelText)]; } @catch (NSException *e) {}
            if (![cur isKindOfClass:[NSString class]] || ![cur length]) cur = nil;
            UIView *from = [pvc isViewLoaded] ? [pvc view] : nil;
            id act = ((id (*)(id, SEL, id, id, int, id))objc_msgSend)(actC, @selector(actionWithTitle:iconImage:style:handler:),
                cur ? [NSString stringWithFormat:@"Playback speed · %@", cur] : @"Playback speed", (TRSheetOutlinedIcon(@[@"PLAYBACK_SPEED", @"SLOW_MOTION_VIDEO", @"SPEED"]) ?: TRSheetYTIcon(420) ?: TRSheetGlyph(@"1x")), 0, ^(id a) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    @try { [vs performSelector:@selector(showMenuFromView:) withObject:from]; } @catch (NSException *e) { NSLog(@"[TubeReplacer] player sheet: speed failed: %@", e); }
                });
            });
            if (act) [rows addObject:act];
        }
        add(@"Watch in VR", TRSheetOutlinedIcon(@[@"VR", @"CARDBOARD", @"VIEW_IN_AR", @"VR_HEADSET"]) ?: TRSheetButtonImage(ov, @"_cardboardButton") ?: TRSheetGlyph(@"VR"), @"didPressCardboard:");
        add(@"Stats for nerds", TRSheetOutlinedIcon(@[@"STATS", @"STATS_FOR_NERDS", @"INSIGHTS", @"ANALYTICS", @"SPARK"]) ?: TRSheetButtonImage(ov, @"_nerdStatsButton") ?: TRSheetGlyph(@"i"), @"didPressNerdStats:");
        if (![rows count]) { %orig; return; }
        for (id r in rows) [sheet performSelector:@selector(addAction:) withObject:r];
        objc_setAssociatedObject(sheet, &kTRSheetOwnerKey, self, OBJC_ASSOCIATION_ASSIGN); // told when the sheet goes away (TRSheetRestore)
        UIViewController *top = TRSheetTopVC();
        ((void (*)(id, SEL, id, BOOL, id))objc_msgSend)(sheet, @selector(presentFromViewController:animated:completion:), top, YES, nil);
        NSLog(@"[TubeReplacer] player sheet: %lu row(s)", (unsigned long)[rows count]);
    } @catch (NSException *e) { NSLog(@"[TubeReplacer] player sheet failed: %@", e); %orig; }
}
%end

// the player's format filters (13.x+): which qualities each takes away, so a quality list that tops out low can be traced.
// The sticky ceiling (the "HD on Wi-Fi only" / data-saving cap) keeps every quality: the tweak's quality setting decides.
static NSString *TRFormatNames(NSArray *fs) {
    NSMutableArray *n = [NSMutableArray array];
    for (id f in fs) { @try { id l = [f respondsToSelector:@selector(qualityLabel)] ? [f performSelector:@selector(qualityLabel)] : nil; [n addObject:[l description] ?: @"?"]; } @catch (NSException *e) {} }
    return [n componentsJoinedByString:@" "];
}
%hook MLStickyCeilingFormatConstraint
- (id)filterFormats:(id)formats {
    id r = %orig;
    if ([formats isKindOfClass:[NSArray class]] && [r isKindOfClass:[NSArray class]] && [r count] < [formats count]) {
        NSLog(@"[TubeReplacer] formats: data cap would keep %@ of %@ - keeping all", TRFormatNames(r), TRFormatNames(formats));
        return formats;
    }
    return r;
}
%end
%hook MLBlockFormatConstraint
- (id)filterFormats:(id)formats {
    id r = %orig;
    if ([formats isKindOfClass:[NSArray class]] && [r isKindOfClass:[NSArray class]] && [r count] < [formats count]) {
        static int n = 0;
        if (n++ < 40) NSLog(@"[TubeReplacer] formats: filter (reason %@) keeps %@ of %@",
                            [self respondsToSelector:@selector(formatSelectionReason)] ? [NSString stringWithFormat:@"%d", ((int (*)(id, SEL))objc_msgSend)(self, @selector(formatSelectionReason))] : @"?", TRFormatNames(r), TRFormatNames(formats));
    }
    return r;
}
%end

// the speech library's own connection: log where it goes and what comes back
%hook NSURLConnection
- (id)initWithRequest:(NSURLRequest *)request delegate:(id)delegate startImmediately:(BOOL)start {
    if ([[[request URL] absoluteString] rangeOfString:@"voice-search"].location != NSNotFound)
        NSLog(@"[TubeReplacer] voice search request: %@ %@ headers=%@ body=%lu bytes", [request HTTPMethod], [request URL], [[request allHTTPHeaderFields] allKeys], (unsigned long)[[request HTTPBody] length]);
    return %orig;
}
- (id)initWithRequest:(NSURLRequest *)request delegate:(id)delegate {
    if ([[[request URL] absoluteString] rangeOfString:@"voice-search"].location != NSNotFound)
        NSLog(@"[TubeReplacer] voice search request: %@ %@ headers=%@ body=%lu bytes", [request HTTPMethod], [request URL], [[request allHTTPHeaderFields] allKeys], (unsigned long)[[request HTTPBody] length]);
    return %orig;
}
%end

// 2.x up to 2.3.1 have no -serverURL: the speech library reads the constant @"http://www.google.com/m/voice-search" directly.
// Point that constant (its __cfstring entry in the app) at the HTTPS address before the app starts.
#import <mach-o/dyld.h>
#import <mach-o/getsect.h>
#import <mach/mach.h>
static const char kTRVoiceHTTPS[] = "https://www.google.com/m/voice-search";
__attribute__((constructor)) static void TRPatchVoiceSearchURL(void) {
    @autoreleasepool {
#ifdef __LP64__
        const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(0);
#else
        const struct mach_header *mh = _dyld_get_image_header(0);
#endif
        if (!mh) return;
        unsigned long size = 0;
        uint8_t *sec = getsectiondata(mh, "__DATA", "__cfstring", &size);
        if (!sec || !size) return;
        typedef struct { uintptr_t isa; uintptr_t flags; const char *str; uintptr_t len; } TRCFConst;
        TRCFConst *cf = (TRCFConst *)sec; unsigned long n = size / sizeof(TRCFConst); int patched = 0;
        for (unsigned long i = 0; i < n; i++) {
            if (!cf[i].str || cf[i].len != 36 || strncmp(cf[i].str, "http://www.google.com/m/voice-search", 36) != 0) continue;
            vm_address_t page = (vm_address_t)&cf[i] & ~(vm_address_t)(PAGE_SIZE - 1);
            vm_protect(mach_task_self(), page, PAGE_SIZE * 2, FALSE, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
            cf[i].str = kTRVoiceHTTPS; cf[i].len = strlen(kTRVoiceHTTPS);
            patched++;
        }
        if (patched) NSLog(@"[TubeReplacer] voice search: server address changed to HTTPS (%d)", patched);
    }
}


%hook NSAssertionHandler
    
- (void) handleFailureInFunction:(NSString *) functionName 
                            file:(NSString *) fileName 
                      lineNumber:(NSInteger) line 
                     description:(NSString *) format {
    NSLog(@"Assert failed! Function %@ @ %@:%i, %@",functionName,fileName,(int)line,format);
    return %orig;
}

- (void)handleFailureInMethod:(SEL)selector 
                        object:(id)object 
                          file:(NSString *)fileName 
                    lineNumber:(NSInteger)line 
                   description:(NSString *)format, ... {
    
    va_list args;
    va_start(args, format);
    NSString *description = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    NSLog(@"[GTM-Assert-Hook] Method: %@ | File: %@:%ld | Error: %@", 
          NSStringFromSelector(selector), 
          fileName.lastPathComponent, 
          (long)line, 
          description);

    %orig;
}

%end

%hook YTItemListHeader
-(void)setItemCount:(unsigned int)count
{
    // NSLog(@"the count is %i",count);
    if (count == 2147483647) return;
    return %orig;
}
%end
#import <execinfo.h>



%hook YTPage 
-(int)totalResults
{
//       void *callstack[128];
//   int frames = backtrace(callstack, 128);
//   char **symbols = backtrace_symbols(callstack, frames);
//   NSMutableString *callstackString = [NSMutableString stringWithFormat:@"uwu >_<"];
//   for (int i = 0; i < frames; i++) {
//   [callstackString appendFormat:@"%s\n", symbols[i]];
//   }
    // NSLog(@"%@", callstackString);
    int orig = %orig;
    NSLog(@"total results 2 = %i", orig);
    return orig;
}
%end
// iPad thumbnails: the 1280x720 picture (hq720) is missing for some (old / low resolution) videos and the cell stayed blank:
// load it here and answer with the 320x180 one (mqdefault) when YouTube has none
@interface TRThumbFallbackProtocol : NSURLProtocol
@end
static NSMutableSet *gTRNoHQ720 = nil, *gTRHasHQ720 = nil;
// whether a video has the 1280x720 thumbnail: 1 yes, 0 no, -1 not known yet (innertube.x checks before listing it)
int TRHQ720Known(NSString *vid) {
    @synchronized ([NSURLProtocol class]) { if ([gTRHasHQ720 containsObject:vid]) return 1; if ([gTRNoHQ720 containsObject:vid]) return 0; }
    return -1;
}
void TRHQ720Note(NSString *vid, BOOL has) {
    @synchronized ([NSURLProtocol class]) {
        if (!gTRNoHQ720) gTRNoHQ720 = [[NSMutableSet alloc] init];
        if (!gTRHasHQ720) gTRHasHQ720 = [[NSMutableSet alloc] init];
        [has ? gTRHasHQ720 : gTRNoHQ720 addObject:vid];
    }
}
@implementation TRThumbFallbackProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)r {
    NSURL *u = [r URL];
    // every hq720 request (the image loader may drop the "trfb" mark from the link)
    return [[u host] isEqualToString:@"i.ytimg.com"] && [[u path] hasSuffix:@"/hq720.jpg"] && ![NSURLProtocol propertyForKey:@"TRThumbFB" inRequest:r];
}
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)r { return r; }
- (void)deliver:(NSData *)d type:(NSString *)type {
    NSHTTPURLResponse *resp = [[[NSHTTPURLResponse alloc] initWithURL:[[self request] URL] statusCode:200 HTTPVersion:@"HTTP/1.1"
                                                         headerFields:@{ @"Content-Type": type ?: @"image/jpeg", @"Content-Length": [NSString stringWithFormat:@"%lu", (unsigned long)[d length]] }] autorelease];
    [[self client] URLProtocol:self didReceiveResponse:resp cacheStoragePolicy:NSURLCacheStorageAllowed];
    [[self client] URLProtocol:self didLoadData:d];
    [[self client] URLProtocolDidFinishLoading:self];
}
- (void)fetch:(NSString *)url then:(void (^)(NSData *, NSInteger))done {
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url] cachePolicy:NSURLRequestReturnCacheDataElseLoad timeoutInterval:20];
    [NSURLProtocol setProperty:@YES forKey:@"TRThumbFB" inRequest:r];
    [NSURLConnection sendAsynchronousRequest:r queue:[NSOperationQueue mainQueue] completionHandler:^(NSURLResponse *resp, NSData *d, NSError *e) {
        done(d, [resp isKindOfClass:[NSHTTPURLResponse class]] ? [(NSHTTPURLResponse *)resp statusCode] : 0);
    }];
}
- (void)startLoading {
    [self retain];
    { static int n = 0; if (n++ < 3) NSLog(@"[TubeReplacer] thumbnail fallback active (%@)", [[self request] URL]); }
    NSArray *pc = [[[self request] URL] pathComponents];
    NSString *vid = [pc count] >= 3 ? pc[[pc count] - 2] : @"";
    NSString *q0 = [[[self request] URL] query];
    // the link as asked (YouTube's own signed hq720 links keep their query), without the tweak's mark
    NSString *hq = ([q0 length] && [q0 rangeOfString:@"trfb=1"].location == NSNotFound) ? [[[self request] URL] absoluteString] : [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/hq720.jpg", vid];
    NSString *mq = [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/mqdefault.jpg", vid];
    BOOL known = TRHQ720Known(vid) == 0;
    void (^fallback)(void) = ^{
        [self fetch:mq then:^(NSData *d2, NSInteger c2) {
            if ([d2 length] && c2 == 200) [self deliver:d2 type:@"image/jpeg"];
            else [[self client] URLProtocol:self didFailWithError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorFileDoesNotExist userInfo:nil]];
            [self release];
        }];
    };
    if (known) { fallback(); return; }
    [self fetch:hq then:^(NSData *d, NSInteger c) {
        if ([d length] && c == 200) { [self deliver:d type:@"image/jpeg"]; [self release]; return; }
        TRHQ720Note(vid, NO);
        NSLog(@"[TubeReplacer] thumbnail %@: no 1280x720 one (http %ld), using the small one", vid, (long)c);
        fallback();
    }];
}
- (void)stopLoading {}
@end

// the apps' own URL sessions (image loading) list their protocol classes themselves: put the fallback in front there too
%hook NSURLSessionConfiguration
- (NSArray *)protocolClasses {
    NSArray *o = %orig;
    Class c = [TRThumbFallbackProtocol class];
    if ([o containsObject:c]) return o;
    return [@[ c ] arrayByAddingObjectsFromArray:o ?: @[]];
}
%end

%ctor {
    [NSURLProtocol registerClass:[TRThumbFallbackProtocol class]];
    // the accounts sign-in page loads its botguard frame (/_/bscframe) too: serve the polyfilled copy from launch (upstream 6b3b27d)
    [NSURLProtocol registerClass:[TRChallengeSolverPolyfillProtocol class]];
}
