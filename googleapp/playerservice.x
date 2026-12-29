// playerservice.x
// TubeReplacer
//
// YouTube 2.2.0 no longer plays videos through YTVideo.streams / YTPlayerController.
// Instead the watch screen asks YTPlayerService for a protobuf YTIPlayerResponse
// (from a long-dead Apiary backend) and feeds its streamingData into
// MLStreamManifest -> MLProxy -> MLPlayer.
//
// We answer -makePlayerRequestWithVideoID:... ourselves: fetch the player data from
// InnerTube, then build a real YTIPlayerResponse (playability, video details and
// playable MP4 formats) so the app's own manifest / proxy / player code runs as-is.
//
// The generated protobuf classes have no static accessors (they are @dynamic and
// resolved at runtime), so everything is driven through selectors by name; the
// names and types come straight from the 2.2.0 binary's property metadata.

#import <Foundation/Foundation.h>
#import "common/challengesolver/challengesolver.h"
#import "common/SABR/TRMuxer.h"
#import "common/SABR/TRSabrStream.h"
#import "common/SABR/TRSabrMedia.h"
@interface TRPOTokenSolver (TRManagerDecl)
-(void)setupPOTokenGenerationWithAuth:(id)authentication;
@end
#import "common/challengesolver/challengesolver-nsig.h"
#import "common/challengesolver/challengesolver-potokens.h"
#import <objc/runtime.h>
#import "common/tls/TRTLS.h"
#import <objc/message.h>
#include "appheaders.h"
#include "Translators/TRRequestBuilder.h"
#include "Translators/TRJSONUtils.h"
#include "common/YoutubeClientType.h"
#include "general.h"

@interface YTPlayerService : YTBaseService
- (void)makePlayerRequestWithVideoID:(NSString *)videoID responseBlock:(id)responseBlock errorBlock:(id)errorBlock;
@end

// appheaders.h declares performErrorBlock:error: with a bogus (void) argument type, so
// call the service's delivery helpers through correctly typed function pointers.
static void TRDeliverResponse(id service, id block, id response) {
    ((void (*)(id, SEL, id, id))objc_msgSend)(service, NSSelectorFromString(@"performResponseBlock:response:"), block, response);
}
static void TRDeliverError(id service, id block, NSError *error) {
    ((void (*)(id, SEL, id, id))objc_msgSend)(service, NSSelectorFromString(@"performErrorBlock:error:"), block, error);
}

// captions.x
extern void TRCacheCaptionTracks(NSString *videoID, NSArray *tracks);
extern BOOL TRHasCaptionTracks(NSString *videoID);
extern NSString *TRCaptionBaseURL(NSString *videoID);

#pragma mark - Protobuf helpers (all by selector name)

static id TRPBBuilder(NSString *messageClass) {
    Class c = NSClassFromString(messageClass);
    if (!c) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(c, NSSelectorFromString(@"builder"));
}

static id TRPBBuild(id builder) {
    return ((id (*)(id, SEL))objc_msgSend)(builder, NSSelectorFromString(@"build"));
}

static SEL TRPBSetter(NSString *key) {
    return NSSelectorFromString([NSString stringWithFormat:@"set%@%@:",
                                 [[key substringToIndex:1] uppercaseString], [key substringFromIndex:1]]);
}

static void TRPBSetObject(id b, NSString *key, id value) {
    if (!b || !value) return;
    ((void (*)(id, SEL, id))objc_msgSend)(b, TRPBSetter(key), value);
}
static void TRPBSetInt(id b, NSString *key, int value) {
    if (!b) return;
    ((void (*)(id, SEL, int))objc_msgSend)(b, TRPBSetter(key), value);
}
static void TRPBSetInt64(id b, NSString *key, long long value) {
    if (!b) return;
    ((void (*)(id, SEL, long long))objc_msgSend)(b, TRPBSetter(key), value);
}
static void TRPBSetUInt64(id b, NSString *key, unsigned long long value) {
    if (!b) return;
    ((void (*)(id, SEL, unsigned long long))objc_msgSend)(b, TRPBSetter(key), value);
}
static void TRPBSetBool(id b, NSString *key, BOOL value) {
    if (!b) return;
    ((void (*)(id, SEL, BOOL))objc_msgSend)(b, TRPBSetter(key), value);
}

// PBArray of message objects (value type 0 == object, taken from +[PBArray arrayWithObject:]).
static id TRPBObjectArray(NSArray *objects) {
    Class c = NSClassFromString(@"PBArray");
    if (!c || ![objects count]) return nil;
    return ((id (*)(id, SEL, id, int))objc_msgSend)(c, NSSelectorFromString(@"arrayWithArray:valueType:"), objects, 0);
}

#pragma mark - Choosing streams

static NSDictionary *TRPlayerPrefs(void) {
    return [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/Preferences/dev.preloading.tubereplacer.preferences.plist"];
}

// Plain (non-ciphered) muxed MP4 formats; the app can play these progressively.
static NSArray *TRMuxedFormats(NSDictionary *json) {
    NSArray *formats = [TRJSONUtils arrayFromJSON:json keyPath:@"streamingData.formats"];
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *f in formats) {
        if (![f isKindOfClass:[NSDictionary class]]) continue;
        NSString *url = f[@"url"], *mime = f[@"mimeType"];
        if (![url length] || ![mime length]) continue;
        BOOL mp4 = [mime hasPrefix:@"video/mp4"] || [mime hasPrefix:@"video/3gpp"];
        BOOL muxed = [mime rangeOfString:@"mp4a"].location != NSNotFound || [mime hasPrefix:@"video/3gpp"];
        BOOL h264 = [mime rangeOfString:@"avc1"].location != NSNotFound || [mime hasPrefix:@"video/3gpp"];
        if (mp4 && muxed && h264) [out addObject:f];
    }
    // itag 18 (360p) first: it is the most widely playable on old devices.
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        BOOL a18 = [[a[@"itag"] description] isEqualToString:@"18"];
        BOOL b18 = [[b[@"itag"] description] isEqualToString:@"18"];
        if (a18 != b18) return a18 ? NSOrderedAscending : NSOrderedDescending;
        return [@([b[@"height"] intValue]) compare:@([a[@"height"] intValue])];
    }];
    return out;
}

static NSString *TRHLSURL(NSDictionary *json) {
    NSString *u = [TRJSONUtils stringFromJSON:json keyPath:@"streamingData.hlsManifestUrl"];
    return [u length] ? u : nil;
}

static BOOL TRPlayable(NSDictionary *json) {
    NSString *status = [TRJSONUtils stringFromJSON:json keyPath:@"playabilityStatus.status"];
    return [status isEqualToString:@"OK"] && ([TRMuxedFormats(json) count] || TRHLSURL(json));
}

static NSArray *TRClientsForPreference(NSString *type) {
    if ([type isEqualToString:@"android"]) return @[[YoutubeClientType androidClient]];
    if ([type isEqualToString:@"androidvr"]) return @[[YoutubeClientType androidVrClient]];
    if ([type isEqualToString:@"visionos"]) return @[[YoutubeClientType visionOSClient], [YoutubeClientType androidVrClient], [YoutubeClientType iosClient]];
    if ([type isEqualToString:@"tv_samsung"]) return @[[YoutubeClientType tvSamsungClient], [YoutubeClientType androidVrClient], [YoutubeClientType visionOSClient], [YoutubeClientType iosClient]];
    if ([type isEqualToString:@"tv_simply"]) return @[[YoutubeClientType tvSimplyClient], [YoutubeClientType androidVrClient], [YoutubeClientType visionOSClient], [YoutubeClientType iosClient]];
    // Default: clients that hand out plain stream URLs without a PO token / cipher.
    return @[[YoutubeClientType androidVrClient], [YoutubeClientType visionOSClient], [YoutubeClientType iosClient], [YoutubeClientType androidClient]];
}

static NSOperationQueue *TRPlayerQueue(void) {
    static NSOperationQueue *q = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = [[NSOperationQueue alloc] init];
        [q setMaxConcurrentOperationCount:2];
    });
    return q;
}

typedef void (^TRPlayerFetchDone)(NSDictionary *json, NSString *failureReason);
static void TRFetchPlayerEx(NSString *videoID, NSArray *clients, NSUInteger index, NSString *firstFailure, BOOL signedIn, TRPlayerFetchDone done);
extern BOOL TRAuthorizeRequestExt(NSMutableURLRequest *req);


// Plain 360p links from the android/iOS clients stop working after about a minute of data. Hand the app a
// 127.0.0.1 link instead: it fetches the real stream in small ranges and swaps in a fresh URL when YouTube says 403.
static BOOL TRUsesOverride(NSString *type) { return [type isEqualToString:@"tuberepair"] || ([type isEqualToString:@"custom"] && [TRPlayerPrefs()[@"CustomStreamURL"] length]); }

static void TRProxyFormats(NSMutableDictionary *json, NSString *videoID, YoutubeClientType *client, BOOL signedIn) {
    NSString *ptype = TRPlayerPrefs()[@"StreamType"];
    NSLog(@"[TubeReplacer] player %@: %@ StreamType=%@ proxy=%@", @TR_BUILD, videoID, ptype ?: @"(default)", TRUsesOverride(ptype) ? @"off (custom server)" : @"on");
    if (TRUsesOverride(ptype)) return;
    for (NSMutableDictionary *f in TRMuxedFormats(json)) {
        if (![f isKindOfClass:[NSMutableDictionary class]]) continue;
        NSString *url = f[@"url"], *itag = [f[@"itag"] description];
        NSString *ua = client.useragent;
        NSString *(^refresh)(void) = ^NSString *{
            // the answer goes into a heap box both sides own: a late callback must not write into this (gone) stack frame
            NSMutableArray *box = [[NSMutableArray alloc] init];
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            dispatch_retain(sem); [box retain];
            TRFetchPlayerEx(videoID, @[client], 0, nil, signedIn, ^(NSDictionary *j, NSString *why) {
                for (NSDictionary *g in TRMuxedFormats(j)) if ([[g[@"itag"] description] isEqualToString:itag] && [g[@"url"] length]) { @synchronized (box) { [box addObject:g[@"url"]]; } break; }
                dispatch_semaphore_signal(sem);
                dispatch_release(sem); [box release];
            });
            dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_SEC));
            dispatch_release(sem);
            NSString *fresh = nil;
            @synchronized (box) { fresh = [box count] ? [[[box firstObject] retain] autorelease] : nil; }
            [box release];
            return fresh;
        };
        NSString *local = TRProxyStream(url, ua, [f[@"contentLength"] longLongValue],
                                        [NSString stringWithFormat:@"%@/itag%@", videoID, itag], refresh);
        // iOS 6: NSJSONSerialization's immutable dictionaries still pass isKindOfClass:NSMutableDictionary, and writing to them throws
        if (local) { @try { f[@"url"] = local; } @catch (NSException *e) { NSLog(@"[TubeReplacer] player stream %@ itag %@: formats are read-only, playing directly", videoID, itag); local = nil; } }
        NSLog(@"[TubeReplacer] player stream %@ itag %@: host=%@ contentLength=%@ -> %@", videoID, itag, [[NSURL URLWithString:url] host], f[@"contentLength"] ?: @"(none)", local ? @"served locally" : @"direct (not proxied)");
        { // one-byte probe of the real stream so a log shows whether YouTube hands the file out
            NSMutableURLRequest *pr = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url] cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:10];
            [pr setValue:@"bytes=0-1" forHTTPHeaderField:@"Range"];
            if ([ua length]) [pr setValue:ua forHTTPHeaderField:@"User-Agent"];
            NSHTTPURLResponse *prr = nil; NSError *pe = nil;
            [NSURLConnection sendSynchronousRequest:pr returningResponse:&prr error:&pe];
            NSLog(@"[TubeReplacer] player stream %@ itag %@: probe http=%ld err=%@", videoID, itag, (long)[prr statusCode], pe);
        }
    }
    if (![TRMuxedFormats(json) count]) NSLog(@"[TubeReplacer] player stream %@: no muxed formats to proxy", videoID);
}

static NSMutableURLRequest *TRPlayerRequest(NSString *videoID, YoutubeClientType *client) {
    NSData *body = [TRRequestBuilder playerBodyWithVideoId:videoID poToken:nil signatureTimestamp:nil client:client];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/player?prettyPrint=false&noauth=1"]
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20.0];
    [req setHTTPMethod:@"POST"];
    [req setHTTPBody:body];
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    if ([client.useragent length]) [req setValue:client.useragent forHTTPHeaderField:@"User-Agent"];
    return req;
}

// Try each client in turn until one yields a playable response.
static void TRFetchPlayer(NSString *videoID, NSArray *clients, NSUInteger index, NSString *firstFailure, TRPlayerFetchDone done) {
    TRFetchPlayerEx(videoID, clients, index, firstFailure, NO, done);
}
static NSNumber *TRSignatureTimestamp(void);
static NSMutableDictionary *TRDecipherStreams(NSDictionary *j);
static void TRFetchPlayerEx(NSString *videoID, NSArray *clients, NSUInteger index, NSString *firstFailure, BOOL signedIn, TRPlayerFetchDone done) {
    if (index >= [clients count]) {
        done(nil, firstFailure ?: @"No playable stream was found for this video.");
        return;
    }
    YoutubeClientType *client = clients[index];
    // the TV clients' links need the player script's n / signature transforms (synchronous): not on the main thread
    if (client.requiresNSig && [NSThread isMainThread]) {
        TRPlayerFetchDone d = [[done copy] autorelease];
        [TRPlayerQueue() addOperationWithBlock:^{ TRFetchPlayerEx(videoID, clients, index, firstFailure, signedIn, d); }];
        return;
    }
    NSData *body = [TRRequestBuilder playerBodyWithVideoId:videoID poToken:nil signatureTimestamp:client.requiresNSig ? TRSignatureTimestamp() : nil client:client];
    BOOL cookies = signedIn || client.allowsCookieAuth;
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:cookies ? @"https://www.youtube.com/youtubei/v1/player?prettyPrint=false" : @"https://www.youtube.com/youtubei/v1/player?prettyPrint=false&noauth=1"]
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                   timeoutInterval:20.0];
    [req setHTTPMethod:@"POST"];
    [req setHTTPBody:body];
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    if ([client.useragent length]) [req setValue:client.useragent forHTTPHeaderField:@"User-Agent"];
    // videos that need a signed-in viewer (age / content checks): ask with the account's cookies
    if (signedIn && !TRAuthorizeRequestExt(req)) { done(nil, firstFailure ?: @"Sign in to watch this video."); return; }
    // clients that take the account's cookies: signed in when there is an account, else without
    if (!signedIn && client.allowsCookieAuth && !TRAuthorizeRequestExt(req)) [req setURL:[NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/player?prettyPrint=false&noauth=1"]];

    [NSURLConnection sendAsynchronousRequest:req queue:TRPlayerQueue()
                           completionHandler:^(NSURLResponse *resp, NSData *data, NSError *err) {
        NSDictionary *json = nil;
        if (data) {
            id parsed = [TRJSONClass() JSONObjectWithData:data options:0 error:nil];
            if ([parsed isKindOfClass:[NSDictionary class]]) json = parsed;
        }
        if (json) {
            // clients that need a visitor id keep theirs (upstream: generated at launch, sent with each request)
            NSString *vd = [TRJSONUtils stringFromJSON:json keyPath:@"responseContext.visitorData"];
            if (client.requiresVisitorData && [vd length]) @synchronized ([YoutubeClientType class]) {
                NSString *path = [[NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES) firstObject] stringByAppendingPathComponent:@"clientvisitordata.plist"];
                NSMutableDictionary *cvd = [NSMutableDictionary dictionaryWithContentsOfFile:path] ?: [NSMutableDictionary dictionary];
                if (![cvd[client.nameProto] isEqual:vd]) { cvd[client.nameProto] = vd; [cvd writeToFile:path atomically:YES]; }
            }
            if (client.requiresNSig && [[TRJSONUtils stringFromJSON:json keyPath:@"playabilityStatus.status"] isEqualToString:@"OK"]) json = TRDecipherStreams(json);
        }
        if (json && TRPlayable(json)) {
            NSMutableDictionary *m = [json isKindOfClass:[NSMutableDictionary class]] ? (NSMutableDictionary *)json : [[json mutableCopy] autorelease];
            TRProxyFormats(m, videoID, client, signedIn);
            done(m, nil);
            return;
        }
        NSString *reason = firstFailure;
        if (!reason && json) {
            NSString *status = [TRJSONUtils stringFromJSON:json keyPath:@"playabilityStatus.status"];
            NSString *why = [TRJSONUtils stringFromJSON:json keyPath:@"playabilityStatus.reason"];
            if ([why length]) reason = why;
            else if ([status length] && ![status isEqualToString:@"OK"]) reason = [NSString stringWithFormat:@"This video is unavailable (%@).", status];
        }
        NSLog(@"[TubeReplacer] player client %lu%@ failed for %@ (%@)", (unsigned long)index, signedIn ? @" (signed in)" : @"", videoID, reason ?: err);
        TRFetchPlayerEx(videoID, clients, index + 1, reason, signedIn, done);
    }];
}

static void TRFetchPlayerJSONOnce(NSString *videoID, BOOL skipTubeX, void (^done)(NSDictionary *json, NSString *failure));
static NSString *gTRTXVisitor;
static NSDictionary *TRBotCheckFallback(NSString *videoID);
static void TRTXPickDevice(void);
static void TRTXEnsureVisitor(void);
static NSDictionary *TRTXPlayer(NSString *videoID, int c);
static NSString *TRTXUserAgent(int c);
static BOOL TRTXBotMode(void);
static void TRTXNoteRound(BOOL allBot);
NSDictionary *TRPreferOriginalAudio(NSDictionary *j);
// Exposed for innertube.x: fetch player JSON trying the plain-URL clients in turn.
// YouTube refuses some requests at random ("Sign in to confirm you're not a bot"); the same video plays a moment later,
// so a round where every client failed is tried again (twice) before the app is told it failed.
void TRFetchPlayerJSON(NSString *videoID, void (^done)(NSDictionary *json, NSString *failure)) {
    TRTXPickDevice(); // a different device for each video
    void (^d0)(NSDictionary *, NSString *) = [[done copy] autorelease];
    // the original audio only (the apps play the first audio stream: often a dubbed language)
    void (^d)(NSDictionary *, NSString *) = [[^(NSDictionary *json, NSString *failure) { d0(TRPreferOriginalAudio(json), failure); } copy] autorelease];
    __block void (^attempt)(int) = nil;
    attempt = [^(int n) {
        TRFetchPlayerJSONOnce(videoID, NO, ^(NSDictionary *json, NSString *failure) {
            BOOL random = !failure || [failure rangeOfString:@"bot"].location != NSNotFound || [failure rangeOfString:@"Sign in"].location != NSNotFound
                          || [failure rangeOfString:@"No playable stream"].location != NSNotFound;
            if (json || n >= 2 || !random) { // a real refusal (private, removed, region ...) is not tried again
                if (n > 0) NSLog(@"[TubeReplacer] player: %@ %@ after %d retr%@", videoID, json ? @"playable" : @"still failing", n, n == 1 ? @"y" : @"ies");
                d(json, failure);
                [attempt release];
                return;
            }
            NSLog(@"[TubeReplacer] player: %@ failed (%@), trying again", videoID, failure);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((n + 1) * 0.8 * NSEC_PER_SEC)), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{ attempt(n + 1); });
        });
    } copy];
    attempt(0);
}

// The TubeX way (StreamType tubex / visionos_tubex): TV, iOS, android and visionOS asked at once through the own TLS,
// the first playable answer in that order wins. All refused as a bot: once more as other devices with a new visitor id.
static void TRTubeXRound(NSString *videoID, void (^done)(NSDictionary *json, NSString *failure)) {
    if (TRTXBotMode()) {
        NSLog(@"[TubeReplacer] player TubeX %@: every client was refused as a bot for the last videos, straight to the other clients", videoID);
        TRFetchPlayerJSONOnce(videoID, YES, done);
        return;
    }
    TRTXEnsureVisitor();
    NSDictionary *winner = nil;
    int wc = 0;
    BOOL allBot = YES;
    for (int round = 0; round < 2 && !winner; round++) {
        if (round == 1) {
            @synchronized ([TRJSONUtils class]) { [gTRTXVisitor release]; gTRTXVisitor = nil; }
            TRTXPickDevice();
            TRTXEnsureVisitor();
            NSLog(@"[TubeReplacer] player TubeX %@: refused as a bot, asking again as other devices", videoID);
        }
        NSArray *clients = @[@7, @5, @3, @101];
        NSMutableDictionary *answers = [NSMutableDictionary dictionary];
        dispatch_group_t g = dispatch_group_create();
        for (NSNumber *cn in clients) {
            dispatch_group_async(g, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
                NSDictionary *j = TRTXPlayer(videoID, [cn intValue]);
                if (j) @synchronized (answers) { answers[cn] = j; }
                [pool drain];
            });
        }
        dispatch_group_wait(g, DISPATCH_TIME_FOREVER);
        dispatch_release(g);
        allBot = YES;
        for (NSNumber *cn in clients) {
            NSDictionary *j = nil;
            @synchronized (answers) { j = [[answers[cn] retain] autorelease]; }
            NSString *st = [TRJSONUtils stringFromJSON:j keyPath:@"playabilityStatus.status"];
            NSString *why = [TRJSONUtils stringFromJSON:j keyPath:@"playabilityStatus.reason"];
            NSLog(@"[TubeReplacer] player TubeX %@ client %d: %@ (%@) hls=%@", videoID, [cn intValue], st ?: @"no answer", why ?: @"-",
                  [TRJSONUtils stringFromJSON:j keyPath:@"streamingData.hlsManifestUrl"] ? @"yes" : @"no");
            if (j && TRPlayable(j)) { winner = j; wc = [cn intValue]; break; }
            if (!j || [st isEqualToString:@"OK"] || !why || [why rangeOfString:@"bot"].location == NSNotFound) allBot = NO;
        }
        if (!winner && !allBot) break;
    }
    TRTXNoteRound(!winner && allBot);
    if (!winner) { TRFetchPlayerJSONOnce(videoID, YES, done); return; }
    NSMutableDictionary *m = [NSMutableDictionary dictionaryWithDictionary:winner];
    id sd = winner[@"streamingData"];
    if ([sd isKindOfClass:[NSDictionary class]]) {
        // the proxy rewrites the stream links in place: a mutable copy all the way down
        NSData *raw = [TRJSONClass() dataWithJSONObject:sd options:0 error:nil];
        id msd = raw ? [TRJSONClass() JSONObjectWithData:raw options:NSJSONReadingMutableContainers error:nil] : nil;
        if (msd) m[@"streamingData"] = msd;
    }
    YoutubeClientType *ct = wc == 5 ? [YoutubeClientType iosClient] : wc == 3 ? [YoutubeClientType androidClient] : wc == 101 ? [YoutubeClientType visionOSClient] : [YoutubeClientType tvSamsungClient];
    ct.useragent = TRTXUserAgent(wc);
    TRProxyFormats(m, videoID, ct, NO);
    done(m, nil);
}

static void TRFetchPlayerJSONOnce(NSString *videoID, BOOL skipTubeX, void (^done)(NSDictionary *json, NSString *failure)) {
    NSString *type = [TRPlayerPrefs() objectForKey:@"StreamType"];
    // The settings app's "custom server" choices: the app gets that stream link instead (like the original tweak).
    NSURL *override = nil;
    if ([type isEqualToString:@"tuberepair"]) override = [NSURL URLWithString:[@"https://tuberepair.uptimetrackers.com/getvideo/" stringByAppendingString:videoID]];
    else if ([type isEqualToString:@"custom"] && [TRPlayerPrefs()[@"CustomStreamURL"] length])
        override = [NSURL URLWithString:[TRPlayerPrefs()[@"CustomStreamURL"] stringByReplacingOccurrencesOfString:@"%v" withString:videoID]];
    if (!override && !skipTubeX) {
        void (^d)(NSDictionary *, NSString *) = [[done copy] autorelease];
        if ([type isEqualToString:@"producer"]) {
            // the creator app (YouTube Studio for iOS, IOS_PRODUCER) as YoutubeLocalProxy 0.7 asks: H.264 up to 1080p, no token
            [TRPlayerQueue() addOperationWithBlock:^{
                NSDictionary *j = TRTXPlayer(videoID, 92);
                BOOL ok = TRPlayable(j);
                id sd = j[@"streamingData"];
                NSLog(@"[TubeReplacer] player creator app %@: %@ (%@) adaptive=%lu", videoID, [TRJSONUtils stringFromJSON:j keyPath:@"playabilityStatus.status"] ?: @"no answer",
                      [TRJSONUtils stringFromJSON:j keyPath:@"playabilityStatus.reason"] ?: @"-", (unsigned long)[([sd isKindOfClass:[NSDictionary class]] ? sd[@"adaptiveFormats"] : nil) count]);
                if (ok) {
                    NSMutableDictionary *m = [[j mutableCopy] autorelease];
                    TRProxyFormats(m, videoID, [YoutubeClientType iosClient], NO);
                    d(m, nil);
                    return;
                }
                TRFetchPlayerJSONOnce(videoID, YES, d);
            }];
            return;
        }
        if ([type isEqualToString:@"tubex"] || [type isEqualToString:@"visionos_tubex"]) {
            [TRPlayerQueue() addOperationWithBlock:^{ TRTubeXRound(videoID, d); }];
            return;
        }
    }
    NSArray *firstClients = TRClientsForPreference(override ? nil : type);
    if (!override) firstClients = [firstClients arrayByAddingObjectsFromArray:@[[YoutubeClientType androidVrClient], [YoutubeClientType visionOSClient]]];
    TRFetchPlayer(videoID, firstClients, 0, nil, ^(NSDictionary *json, NSString *failure) {
        if (!override && !json) {
            // age / content gated videos (an end card or link can lead to one): retry as the signed-in account
            TRFetchPlayerEx(videoID, @[[YoutubeClientType androidClient], [YoutubeClientType androidVrClient]], 0, nil, YES, ^(NSDictionary *sj, NSString *sf) {
                NSLog(@"[TubeReplacer] player: signed-in retry for %@: %@", videoID, sj ? @"playable" : (sf ?: @"failed"));
                if (!sj && [failure rangeOfString:@"bot"].location != NSNotFound) {
                    // the bot check: the same request with a visitor id, and through the apps' own API host
                    [TRPlayerQueue() addOperationWithBlock:^{
                        NSDictionary *vj = TRBotCheckFallback(videoID);
                        done(vj, vj ? nil : failure);
                    }];
                    return;
                }
                done(sj, sj ? nil : (failure ?: sf));
            });
            return;
        }
        // a live stream has no file for the custom server to give (it returns a clip that ends and restarts): play the live manifest
        if (override && json && [json[@"videoDetails"] isKindOfClass:[NSDictionary class]] && [json[@"videoDetails"][@"isLive"] boolValue] && TRHLSURL(json)) {
            NSLog(@"[TubeReplacer] player: %@ is live, skipping the %@ server", videoID, type);
            done(json, nil); return;
        }
        if (!override) { done(json, failure); return; }
        NSMutableDictionary *m = json ? [[json mutableCopy] autorelease] : [NSMutableDictionary dictionary];
        if (!json) {
            m[@"playabilityStatus"] = @{ @"status": @"OK" };
            m[@"videoDetails"] = @{ @"videoId": videoID, @"title": @"", @"lengthSeconds": @"0" };
        }
        m[@"streamingData"] = @{ @"formats": @[ @{ @"itag": @18, @"url": [override absoluteString], @"mimeType": @"video/mp4; codecs=\"avc1.42001E, mp4a.40.2\"",
                                                   @"width": @640, @"height": @360, @"bitrate": @0, @"quality": @"medium" } ] };
        done(m, nil);
    });
}

#pragma mark - Building YTIPlayerResponse

static id TRMakeRange(NSDictionary *r) {
    if (![r isKindOfClass:[NSDictionary class]] || !r[@"start"] || !r[@"end"]) return nil;
    id b = TRPBBuilder(@"YTIRange");
    if (!b) return nil;
    TRPBSetInt(b, @"start", (int)[r[@"start"] longLongValue]);
    TRPBSetInt(b, @"end", (int)[r[@"end"] longLongValue]);
    return TRPBBuild(b);
}

static id TRMakeFormatStreamEx(NSString *url, NSString *mime, int itag, int bitrate, int width, int height,
                               long long contentLength, NSString *quality, NSDictionary *initRange, NSDictionary *indexRange) {
    id b = TRPBBuilder(@"YTIFormatStream");
    if (!b) return nil;
    TRPBSetInt(b, @"itag", itag);
    TRPBSetObject(b, @"url", url);
    TRPBSetObject(b, @"mimeType", mime);
    TRPBSetInt(b, @"bitrate", bitrate);
    TRPBSetInt(b, @"width", width);
    TRPBSetInt(b, @"height", height);
    if (contentLength > 0) TRPBSetInt64(b, @"contentLength", contentLength);
    TRPBSetObject(b, @"quality", quality);
    TRPBSetObject(b, @"initRange", TRMakeRange(initRange));
    TRPBSetObject(b, @"indexRange", TRMakeRange(indexRange));
    TRPBSetBool(b, @"stereo3D", NO);
    TRPBSetBool(b, @"rtsp", NO);
    return TRPBBuild(b);
}

// the same with the frame rate and its quality name ("720p60"): the apps name a format "720p60" from its fps, so the 30 and
// 60 fps streams of one quality are two entries in the quality menu
static id TRMakeFormatStreamFL(NSString *url, NSString *mime, int itag, int bitrate, int width, int height, long long contentLength,
                               NSString *quality, int fps, NSString *label) {
    id b = TRPBBuilder(@"YTIFormatStream");
    if (!b) return nil;
    TRPBSetInt(b, @"itag", itag);
    TRPBSetObject(b, @"url", url);
    TRPBSetObject(b, @"mimeType", mime);
    TRPBSetInt(b, @"bitrate", bitrate);
    TRPBSetInt(b, @"width", width);
    TRPBSetInt(b, @"height", height);
    if (contentLength > 0) TRPBSetInt64(b, @"contentLength", contentLength);
    TRPBSetObject(b, @"quality", quality);
    // (no fps field: with it set above 30, 13.x drops the 60 fps HD formats on devices it thinks cannot play them -
    // the menu then topped out at 480p; the name still tells the two apart)
    (void)fps;
    if ([label length] && [b respondsToSelector:TRPBSetter(@"qualityLabel")]) TRPBSetObject(b, @"qualityLabel", label);
    TRPBSetBool(b, @"stereo3D", NO);
    TRPBSetBool(b, @"rtsp", NO);
    return TRPBBuild(b);
}
static id TRMakeFormatStream(NSString *url, NSString *mime, int itag, int bitrate, int width, int height,
                             long long contentLength, NSString *quality) {
    return TRMakeFormatStreamEx(url, mime, itag, bitrate, width, height, contentLength, quality, nil, nil);
}

#pragma mark - HD (adaptive video + audio, merged by the app)

// Settings > Video > Playback quality: auto (best, up to 1080p) / 1080 / 720 / 480 / 360 (plain 360p stream, no HD)
static int TRMaxHeight(void) {
    id q = [TRPlayerPrefs() objectForKey:@"PlaybackQuality"];
    int h = [q respondsToSelector:@selector(intValue)] ? [q intValue] : 0;
    if ([q isKindOfClass:[NSString class]] && [(NSString *)q isEqualToString:@"auto"]) h = 0;
    return h > 0 ? h : 1080;
}

// "auto" keeps the muxed 360p stream next to the HD ones (always plays); an explicit 1080/720/480 uses HD streams only
static BOOL TRHDOnly(void) {
    id q = [TRPlayerPrefs() objectForKey:@"PlaybackQuality"];
    return [q respondsToSelector:@selector(intValue)] && ![q isKindOfClass:[NSString class]] ? [q intValue] > 360 : ([q isKindOfClass:[NSString class]] && [(NSString *)q intValue] > 360);
}

static BOOL TRHDEnabled(void) {
    id v = [TRPlayerPrefs() objectForKey:@"DisableHD"];
    return !(v && [v boolValue]) && TRMaxHeight() > 360;
}

static BOOL TRHasRanges(NSDictionary *f) {
    return [f[@"initRange"] isKindOfClass:[NSDictionary class]] && [f[@"indexRange"] isKindOfClass:[NSDictionary class]];
}

// H.264 video-only and AAC audio-only MP4 streams with plain URLs (what the apps' DASH-era merger reads).
// a stream's quality name as a number (1080 for "1080p60"): YouTube names it by the short side, so wide-screen
// 1920x800 is 1080p and a vertical 1080x1920 is 1080p too (their heights, 800 / 1920, missed the quality list)
static int TRQualityOf(NSDictionary *f) {
    int q = 0;
    NSString *ql = [f[@"qualityLabel"] isKindOfClass:[NSString class]] ? f[@"qualityLabel"] : nil;
    if ([ql length]) q = [ql intValue];
    if (q <= 0) {
        int w = [f[@"width"] intValue], h = [f[@"height"] intValue];
        int s = (w > 0 && h > 0) ? MIN(w, h) : h;
        int stds[] = { 2160, 1440, 1080, 720, 480, 360, 240, 144 };
        q = s;
        for (int i = 0; i < 8; i++) if (s >= stds[i] * 0.85) { q = stds[i]; break; }
    }
    return q;
}
static int TRFpsOf(NSDictionary *f) { int r = [f[@"fps"] intValue]; return r > 0 ? r : 30; }
// Settings > HD frame rate: 30 (default) or 60 - which one of a quality's two streams is used when a video has both
static BOOL TRWants60(void) { id v = [TRPlayerPrefs() objectForKey:@"HDFrameRate"]; return [v respondsToSelector:@selector(intValue)] && [v intValue] == 60; }
static NSArray *TRAdaptiveVideo(NSDictionary *json) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *f in ([TRJSONUtils arrayFromJSON:json keyPath:@"streamingData.adaptiveFormats"] ?: @[])) {
        if (![f isKindOfClass:[NSDictionary class]]) continue;
        NSString *url = f[@"url"], *mime = f[@"mimeType"];
        if (![url length] || ![mime hasPrefix:@"video/mp4"] || [mime rangeOfString:@"avc1"].location == NSNotFound) continue;
        if ([mime rangeOfString:@"mp4a"].location != NSNotFound || !TRHasRanges(f)) continue;
        int q = TRQualityOf(f);
        if (q < 144 || q > MIN(1080, TRMaxHeight())) continue;
        [out addObject:f];
    }
    // best first; of two streams of one quality the 30 fps one first (the 60 fps ones are heavy for old devices)
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        int qa = TRQualityOf(a), qb = TRQualityOf(b);
        if (qa != qb) return qa > qb ? NSOrderedAscending : NSOrderedDescending;
        int fa = TRFpsOf(a) > 30, fb = TRFpsOf(b) > 30;
        if (TRWants60()) { fa = !fa; fb = !fb; }
        return fa == fb ? NSOrderedSame : (fa ? NSOrderedDescending : NSOrderedAscending);
    }];
    return out;
}

static NSArray *TRAdaptiveAudio(NSDictionary *json) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *f in ([TRJSONUtils arrayFromJSON:json keyPath:@"streamingData.adaptiveFormats"] ?: @[])) {
        if (![f isKindOfClass:[NSDictionary class]]) continue;
        NSString *url = f[@"url"], *mime = f[@"mimeType"];
        if (![url length] || ![mime hasPrefix:@"audio/mp4"] || [mime rangeOfString:@"mp4a"].location == NSNotFound || !TRHasRanges(f)) continue;
        [out addObject:f];
    }
    // itag 140 (128 kbps AAC-LC) first: the one every DASH-era player expects
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        BOOL a140 = [[a[@"itag"] description] isEqualToString:@"140"], b140 = [[b[@"itag"] description] isEqualToString:@"140"];
        if (a140 != b140) return a140 ? NSOrderedAscending : NSOrderedDescending;
        return [@([b[@"bitrate"] intValue]) compare:@([a[@"bitrate"] intValue])];
    }];
    return [out count] > 2 ? [out subarrayWithRange:NSMakeRange(0, 2)] : out;
}

static NSString *TRQualityName(int h) {
    if (h >= 1080) return @"hd1080";
    if (h >= 720) return @"hd720";
    if (h >= 480) return @"large";
    if (h >= 360) return @"medium";
    if (h >= 240) return @"small";
    return @"tiny";
}

// Does the stream URL really answer a ranged GET? (Googlevideo refuses some URLs without a PO token.)
static void TRProbeStream(NSString *url, NSString *ua, void (^done)(BOOL ok)) {
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:12.0];
    [req setValue:@"bytes=0-1" forHTTPHeaderField:@"Range"];
    if ([ua length]) [req setValue:ua forHTTPHeaderField:@"User-Agent"];
    [NSURLConnection sendAsynchronousRequest:req queue:TRPlayerQueue()
                           completionHandler:^(NSURLResponse *resp, NSData *data, NSError *err) {
        NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? [(NSHTTPURLResponse *)resp statusCode] : 0;
        done(!err && (code == 200 || code == 206) && [data length] > 0);
    }];
}

// ---- web (Safari) client HLS: its HLS manifest needs no GVS PO token (yt-dlp PO Token Guide); the player call may want one ----
static NSData *TRSyncGET(NSString *url, NSString *ua, NSString *range, NSInteger *code) {
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:15.0];
    if ([ua length]) [req setValue:ua forHTTPHeaderField:@"User-Agent"];
    if (range) [req setValue:range forHTTPHeaderField:@"Range"];
    NSHTTPURLResponse *resp = nil;
    NSData *d = [NSURLConnection sendSynchronousRequest:req returningResponse:&resp error:nil];
    if (code) *code = [resp statusCode];
    return d;
}

static NSString *TRAbsURL(NSString *base, NSString *ref) {
    if ([ref hasPrefix:@"http"]) return ref;
    return [[NSURL URLWithString:ref relativeToURL:[NSURL URLWithString:base]] absoluteString];
}

// Returns the master playlist URL when it lists 480p+ variants whose playlist and first segment really load, else nil.
static NSString *TRWebHLSForVideo(NSString *videoID) {
    @try {
        YoutubeClientType *client = [YoutubeClientType webClient];
        NSString *poToken = nil;
        NSNumber *sts = nil;
        @try {
            TRPOTokenSolver *solver = [TRPOTokenSolver sharedInstance];
            if ([solver respondsToSelector:@selector(mintPOTokenOrColdStart:)]) poToken = [solver mintPOTokenOrColdStart:videoID];
            if ([solver nsigSignatureTimestamp] > 0) sts = @([solver nsigSignatureTimestamp]);
        } @catch (NSException *e) {}
        NSMutableURLRequest *req = TRPlayerRequest(videoID, client);
        [req setHTTPBody:[TRRequestBuilder playerBodyWithVideoId:videoID poToken:poToken signatureTimestamp:sts client:client]];
        NSHTTPURLResponse *resp = nil;
        NSData *data = [NSURLConnection sendSynchronousRequest:req returningResponse:&resp error:nil];
        id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        NSDictionary *json = [parsed isKindOfClass:[NSDictionary class]] ? parsed : nil;
        NSString *st = [TRJSONUtils stringFromJSON:json keyPath:@"playabilityStatus.status"];
        NSString *master = TRHLSURL(json);
        NSLog(@"[TubeReplacer] HD: web player http=%ld status=%@ hls=%@ potoken=%@", (long)[resp statusCode], st, master ? @"yes" : @"no", poToken ? @"yes" : @"no");
        if (![master length]) return nil;
        NSInteger code = 0;
        NSData *md = TRSyncGET(master, client.useragent, nil, &code);
        NSString *ms = md ? [[[NSString alloc] initWithData:md encoding:NSUTF8StringEncoding] autorelease] : nil;
        if (code != 200 || ![ms hasPrefix:@"#EXTM3U"]) { NSLog(@"[TubeReplacer] HD: web master playlist http=%ld", (long)code); return nil; }
        // best variant (<= 1080p, avc1)
        NSArray *lines = [ms componentsSeparatedByString:@"\n"];
        int bestH = 0; NSString *bestURI = nil;
        for (NSUInteger i = 0; i + 1 < [lines count]; i++) {
            NSString *l = lines[i];
            if (![l hasPrefix:@"#EXT-X-STREAM-INF"]) continue;
            NSRange r = [l rangeOfString:@"RESOLUTION="];
            int h = 0;
            if (r.location != NSNotFound) {
                NSString *rest = [l substringFromIndex:r.location + r.length];
                NSArray *wh = [[[rest componentsSeparatedByString:@","] objectAtIndex:0] componentsSeparatedByString:@"x"];
                if ([wh count] == 2) h = [wh[1] intValue];
            }
            BOOL avc = [l rangeOfString:@"avc1"].location != NSNotFound;
            NSString *uri = [lines[i + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (avc && h <= 1080 && h > bestH && [uri length]) { bestH = h; bestURI = uri; }
        }
        if (bestH < 480 || !bestURI) { NSLog(@"[TubeReplacer] HD: web HLS has no 480p+ avc1 variant (best %d)", bestH); return nil; }
        NSString *vurl = TRAbsURL(master, bestURI);
        NSData *vd = TRSyncGET(vurl, client.useragent, nil, &code);
        NSString *vs = vd ? [[[NSString alloc] initWithData:vd encoding:NSUTF8StringEncoding] autorelease] : nil;
        if (code != 200 || ![vs hasPrefix:@"#EXTM3U"]) { NSLog(@"[TubeReplacer] HD: web variant playlist http=%ld", (long)code); return nil; }
        NSString *seg = nil;
        for (NSString *l in [vs componentsSeparatedByString:@"\n"]) {
            NSString *t = [l stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if ([t length] && ![t hasPrefix:@"#"]) { seg = t; break; }
            if ([t hasPrefix:@"#EXT-X-MAP"]) { NSRange u = [t rangeOfString:@"URI=\""]; if (u.location != NSNotFound) { NSString *x = [t substringFromIndex:u.location + 5]; seg = [[x componentsSeparatedByString:@"\""] objectAtIndex:0]; break; } }
        }
        if (![seg length]) return nil;
        TRSyncGET(TRAbsURL(vurl, seg), client.useragent, @"bytes=0-1", &code);
        if (code != 200 && code != 206) { NSLog(@"[TubeReplacer] HD: web HLS segment http=%ld", (long)code); return nil; }
        NSLog(@"[TubeReplacer] HD: web HLS ok for %@ (%dp)", videoID, bestH);
        return master;
    } @catch (NSException *e) {
        NSLog(@"[TubeReplacer] HD: web HLS failed %@", e);
        return nil;
    }
}

// signatureTimestamp of the current web player script (the web player call is refused with "page needs to be reloaded" without it)
static NSNumber *TRSignatureTimestamp(void) {
    static NSNumber *cached = nil; static NSTimeInterval at = 0;
    @synchronized ([TRJSONUtils class]) { if (cached && [NSDate timeIntervalSinceReferenceDate] - at < 6 * 3600) return cached; }
    @try {
        TRPOTokenSolver *solver = [TRPOTokenSolver sharedInstance];
        if ([solver nsigSignatureTimestamp] > 0) { NSNumber *n = @([solver nsigSignatureTimestamp]); @synchronized ([TRJSONUtils class]) { cached = [n retain]; at = [NSDate timeIntervalSinceReferenceDate]; } return n; }
    } @catch (NSException *e) {}
    NSInteger code = 0;
    NSData *d = TRSyncGET(@"https://www.youtube.com/iframe_api", nil, nil, &code);
    NSString *t = d ? [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] autorelease] : nil;
    NSRange r = [t rangeOfString:@"player\\/"];
    if (r.location == NSNotFound) { NSLog(@"[TubeReplacer] sts: no player id (http %ld)", (long)code); return nil; }
    NSString *rest = [t substringFromIndex:r.location + r.length];
    NSRange e = [rest rangeOfString:@"\\/"];
    if (e.location == NSNotFound || e.location > 16) return nil;
    NSString *hash = [rest substringToIndex:e.location];
    NSData *js = TRSyncGET([NSString stringWithFormat:@"https://www.youtube.com/s/player/%@/player_ias.vflset/en_US/base.js", hash], nil, nil, &code);
    NSString *src = js ? [[[NSString alloc] initWithData:js encoding:NSUTF8StringEncoding] autorelease] : nil;
    NSNumber *out = nil;
    for (NSString *key in @[@"signatureTimestamp:", @"sts:"]) {
        NSRange k = [src rangeOfString:key];
        if (k.location == NSNotFound) continue;
        int v = [[src substringWithRange:NSMakeRange(k.location + k.length, MIN((NSUInteger)6, [src length] - k.location - k.length))] intValue];
        if (v > 10000) { out = @(v); break; }
    }
    NSLog(@"[TubeReplacer] sts: player %@ -> %@ (script http %ld)", hash, out ?: @"-", (long)code);
    if (out) @synchronized ([TRJSONUtils class]) { cached = [out retain]; at = [NSDate timeIntervalSinceReferenceDate]; }
    return out;
}


static NSMutableArray *TRLiveSabrStreams(void) {
    static NSMutableArray *a = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ a = [[NSMutableArray alloc] init]; });
    return a;
}

static void TRAdoptSabrStream(TRSabrStream *stream) {
    NSMutableArray *live = TRLiveSabrStreams();
    @synchronized (live) {
        [live addObject:stream];
        // the app may already be asking for the next video: keep the current and the previous one
        while ([live count] > 2) {
            TRSabrStream *old = [live objectAtIndex:0];
            [old cleanup];
            [live removeObjectAtIndex:0];
        }
    }
}

// Build + start a SABR stream from a web-client player response. Returns the HLS URL or nil.
static TRSabrStream *TRCreateSabrStream(NSString *videoID, NSDictionary *webJSON, int maxHeight) {
    NSString *sabrURL = [TRJSONUtils stringFromJSON:webJSON keyPath:@"streamingData.serverAbrStreamingUrl"];
    NSString *ustreamConfig = [TRJSONUtils stringFromJSON:webJSON keyPath:@"playerConfig.mediaCommonConfig.mediaUstreamerRequestConfig.videoPlaybackUstreamerConfig"];
    NSString *pstatus = [TRJSONUtils stringFromJSON:webJSON keyPath:@"playabilityStatus.status"];
    NSString *preason = [TRJSONUtils stringFromJSON:webJSON keyPath:@"playabilityStatus.reason"];
    NSLog(@"[TubeReplacer] SABR: web player status=%@ reason=%@ sabrURL=%d ustreamConfig=%d adaptive=%lu keys=%@", pstatus, preason, (int)[sabrURL length] > 0, (int)[ustreamConfig length] > 0,
          (unsigned long)[[TRJSONUtils arrayFromJSON:webJSON keyPath:@"streamingData.adaptiveFormats"] count],
          [[[webJSON[@"streamingData"] isKindOfClass:[NSDictionary class]] ? webJSON[@"streamingData"] : @{} allKeys] componentsJoinedByString:@","]);
    if (![sabrURL length] || ![ustreamConfig length]) return nil;

    NSMutableArray *adaptive = [NSMutableArray array];
    for (NSDictionary *f in [TRJSONUtils arrayFromJSON:webJSON keyPath:@"streamingData.adaptiveFormats"]) {
        NSString *mime = f[@"mimeType"];
        if ([mime rangeOfString:@"codecs=\"vp9"].location != NSNotFound) continue;  // no VP9 / AV1 / Opus on these devices
        if ([mime rangeOfString:@"codecs=\"vp09"].location != NSNotFound) continue;
        if ([mime rangeOfString:@"codecs=\"av01"].location != NSNotFound) continue;
        if ([mime rangeOfString:@"codecs=\"opus"].location != NSNotFound) continue;
        TRAdaptiveFormat *format = [[[TRAdaptiveFormat alloc] init] autorelease];
        format.itag = [f[@"itag"] unsignedIntValue];
        format.url = f[@"url"];
        format.xtags = f[@"xtags"];
        format.mimeType = mime;
        format.bitrate = [f[@"bitrate"] unsignedIntValue];
        format.width = [f[@"width"] intValue];
        format.height = [f[@"height"] intValue];
        format.lastModified = f[@"lastModified"];
        if (f[@"contentLength"]) format.contentLength = strtoul([[f[@"contentLength"] description] UTF8String], NULL, 10);
        format.quality = f[@"quality"];
        format.qualityLabel = f[@"qualityLabel"];
        format.fps = [f[@"fps"] intValue];
        format.projectionType = f[@"projectionType"];
        format.averageBitrate = [f[@"averageBitrate"] unsignedIntValue];
        if (f[@"approxDurationMs"]) format.approxDurationMs = strtoul([[f[@"approxDurationMs"] description] UTF8String], NULL, 10);
        format.qualityOrdinal = f[@"qualityOrdinal"];
        format.loudnessDb = [f[@"loudnessDb"] doubleValue];
        format.trackAbsoluteLoudnessLkfs = [f[@"trackAbsoluteLoudnessLkfs"] doubleValue];
        format.audioSampleRate = [f[@"audioSampleRate"] intValue];
        format.audioQuality = f[@"audioQuality"];
        [adaptive addObject:format];
    }
    if (![adaptive count]) { NSLog(@"[TubeReplacer] SABR: no H.264/AAC formats left after filtering"); return nil; }

    __block TRSabrStream *stream = nil;
    void (^make)(void) = ^{
        stream = [[TRSabrStream alloc] initWithStreamUrl:sabrURL ustreamConfig:ustreamConfig formats:adaptive videoId:videoID];
        stream.maxHeight = maxHeight;
        // these apps have no hook that reloads the player or reports the play position
        stream.currentPlayerTimeFunction = ^double{ return 0.0; };
        stream.reloadPlayerFunction = ^{ NSLog(@"[TubeReplacer] SABR stream asked for a player reload (ignored)"); };
        [stream start];
    };
    if ([NSThread isMainThread]) make(); else dispatch_sync(dispatch_get_main_queue(), make);
    if (!stream) return nil;
    [stream autorelease];

    for (int i = 0; i < 60 && stream.httpServerRunner.port == 0 && !stream.isStreamBad; i++) [NSThread sleepForTimeInterval:0.05];
    if (stream.isStreamBad) { NSLog(@"[TubeReplacer] SABR: no usable stream for %@", videoID); return nil; }
    return stream;
}

__attribute__((unused)) static NSString *TRStartSabrHLS(NSString *videoID, NSDictionary *webJSON) {
    TRSabrStream *stream = TRCreateSabrStream(videoID, webJSON, 0);
    if (!stream || stream.httpServerRunner.port == 0) return nil;
    TRAdoptSabrStream(stream);
    return [[stream URL] absoluteString];
}

// The token solver (botguard + signature timestamp) is normally started by the old device-registration
// hook, which the newer apps never reach. Start it ourselves; the web player refuses to answer without it.
static void TREnsureSolverStarted(void) {
    TRPOTokenSolver *solver = [TRPOTokenSolver sharedInstance];
    if ([solver isReadyToMintTokens] || [solver isPOTokenEngineStarting]) return;
    NSLog(@"[TubeReplacer] HD: starting the token engine");
    if (![solver errorAlert]) solver.errorAlert = ^(NSString *text) { NSLog(@"[TubeReplacer] token engine: %@", text); };
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([solver isReadyToMintTokens] || [solver isPOTokenEngineStarting]) return;
        [solver setupPOTokenGenerationWithAuth:nil];
    });
}


// Web client SABR -> local HLS (the stream the vanilla tweak plays on 1.x/2.0). Returns the master playlist URL or nil.
__attribute__((unused)) static NSString *TRSabrHLSForVideo(NSString *videoID) {
    @try {
        TRPOTokenSolver *solver = [TRPOTokenSolver sharedInstance];
        TREnsureSolverStarted();
        for (int i = 0; i < 100 && ![solver isWebViewReady]; i++) [NSThread sleepForTimeInterval:0.1];
        for (int i = 0; i < 100 && [solver nsigSignatureTimestamp] <= 0 && ![solver nsigJS]; i++) [NSThread sleepForTimeInterval:0.1];
        NSLog(@"[TubeReplacer] SABR: solver webview=%d nsigJS=%@ ts=%d engineReady=%d", (int)[solver isWebViewReady], [solver nsigJS] ? @"yes" : @"no", (int)[solver nsigSignatureTimestamp], (int)[solver isReadyToMintTokens]);
        NSString *poToken = [solver respondsToSelector:@selector(mintPOTokenOrColdStart:)] ? [solver mintPOTokenOrColdStart:videoID] : nil;
        NSNumber *sts = TRSignatureTimestamp();
        YoutubeClientType *c = [YoutubeClientType webClient];
        NSData *body = [TRRequestBuilder playerBodyWithVideoId:videoID poToken:poToken signatureTimestamp:sts client:c];
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/player?prettyPrint=false"]
                                                           cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20.0];
        [req setHTTPMethod:@"POST"]; [req setHTTPBody:body];
        [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        if ([c.useragent length]) [req setValue:c.useragent forHTTPHeaderField:@"User-Agent"];
        NSData *data = [NSURLConnection sendSynchronousRequest:req returningResponse:nil error:nil];
        id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        return [parsed isKindOfClass:[NSDictionary class]] ? TRStartSabrHLS(videoID, parsed) : nil;
    } @catch (NSException *e) { NSLog(@"[TubeReplacer] SABR failed: %@", e); return nil; }
}

// ---- SABR download + local merge: the web player only offers SABR, so fetch the whole video through it and
// merge video + audio into one progressive MP4 on 127.0.0.1 (the muxed kind of stream the old apps accept) ----
static NSMutableDictionary *TRSabrMuxEntries(void) {
    static NSMutableDictionary *d = nil; static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [[NSMutableDictionary alloc] init]; });
    return d;
}

static NSDictionary *TRMuxedEntry(NSDictionary *v, NSDictionary *a, NSString *url, long long length);
static NSDictionary *TRSabrMuxEntry(NSString *videoID, NSDictionary *primary) {
    int seconds = [[TRJSONUtils stringFromJSON:primary keyPath:@"videoDetails.lengthSeconds"] intValue];
    if (seconds <= 0 || seconds > 20 * 60) { NSLog(@"[TubeReplacer] SABR mux: %@ is %d s long, not downloading it (limit 20 min)", videoID, seconds); return nil; }
    @synchronized (TRSabrMuxEntries()) {
        NSDictionary *hit = TRSabrMuxEntries()[videoID];
        if (hit) {
            int st = TRMuxJobWait(hit[@"url"], 28);
            if (st == 1) return hit;
            if (st == 0) return nil;
            [TRSabrMuxEntries() removeObjectForKey:videoID];
        }
    }
    @try {
        TRPOTokenSolver *solver = [TRPOTokenSolver sharedInstance];
        TREnsureSolverStarted();
        for (int i = 0; i < 100 && ![solver isWebViewReady]; i++) [NSThread sleepForTimeInterval:0.1];
        for (int i = 0; i < 100 && [solver nsigSignatureTimestamp] <= 0 && ![solver nsigJS]; i++) [NSThread sleepForTimeInterval:0.1];
        NSString *poToken = [solver respondsToSelector:@selector(mintPOTokenOrColdStart:)] ? [solver mintPOTokenOrColdStart:videoID] : nil;
        NSNumber *sts = TRSignatureTimestamp();
        YoutubeClientType *c = [YoutubeClientType webClient];
        NSData *body = [TRRequestBuilder playerBodyWithVideoId:videoID poToken:poToken signatureTimestamp:sts client:c];
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/player?prettyPrint=false"]
                                                           cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20.0];
        [req setHTTPMethod:@"POST"]; [req setHTTPBody:body];
        [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        if ([c.useragent length]) [req setValue:c.useragent forHTTPHeaderField:@"User-Agent"];
        NSData *data = [NSURLConnection sendSynchronousRequest:req returningResponse:nil error:nil];
        id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if (![parsed isKindOfClass:[NSDictionary class]]) return nil;
        int cap = TRMaxHeight();
        TRSabrStream *stream = TRCreateSabrStream(videoID, parsed, cap);
        if (!stream) return nil;
        [stream retain];
        NSString *url = TRMuxStartLocalJob(videoID, ^NSDictionary *(NSString **why) {
            TRSabrMedia *V = stream.videoStream, *A = stream.audioStream;
            NSTimeInterval t0 = [NSDate timeIntervalSinceReferenceDate];
            // wait for both init segments and the segment lists
            while (!(V.isReadyForPlayback && A.isReadyForPlayback && [V.segmentIndexes count] && [A.segmentIndexes count])) {
                if (stream.isStreamBad || [NSDate timeIntervalSinceReferenceDate] - t0 > 40) { *why = @"SABR never became ready"; return nil; }
                [NSThread sleepForTimeInterval:0.2];
            }
            NSUInteger nv = [V.segmentIndexes count], na = [A.segmentIndexes count];
            NSLog(@"[TubeReplacer] SABR mux %@: itag %d video %lu segments, itag %d audio %lu segments", videoID, V.itag, (unsigned long)nv, A.itag, (unsigned long)na);
            NSUInteger lastV = 0, lastA = 0; int stalls = 0; NSTimeInterval lastLog = 0;
            while (YES) {
                NSUInteger fv = 0, fa = 0; // first missing segment (1-based), 0 = none
                for (NSUInteger i = 1; i <= nv; i++) if (!V.segmentData[@(i)]) { fv = i; break; }
                for (NSUInteger i = 1; i <= na; i++) if (!A.segmentData[@(i)]) { fa = i; break; }
                if (!fv && !fa) break;
                if (stream.isStreamBad) { *why = @"SABR failed"; return nil; }
                NSUInteger haveV = [V.segmentData count], haveA = [A.segmentData count];
                if (haveV == lastV && haveA == lastA) { if (++stalls > 40) { *why = @"SABR stalled"; return nil; } } else stalls = 0;
                lastV = haveV; lastA = haveA;
                // time of the earliest missing segment, ms
                uint32_t tv = fv ? (fv == 1 ? 0 : [V.segmentIndexesCombined[fv - 2] unsignedIntValue]) : UINT32_MAX;
                uint32_t ta = fa ? (fa == 1 ? 0 : [A.segmentIndexesCombined[fa - 2] unsignedIntValue]) : UINT32_MAX;
                uint32_t tms = MIN(tv, ta);
                if ([NSDate timeIntervalSinceReferenceDate] - lastLog > 3) {
                    lastLog = [NSDate timeIntervalSinceReferenceDate];
                    NSLog(@"[TubeReplacer] SABR mux %@: video %lu/%lu audio %lu/%lu (asking from %u ms, busy=%d)", videoID, (unsigned long)haveV, (unsigned long)nv, (unsigned long)haveA, (unsigned long)na, (unsigned)tms, (int)stream.currentlyRequestingInNormal);
                }
                if (!stream.currentlyRequestingInNormal) [stream requestAdditionalData:(int)tms state:TRSabrBufferingNormal];
                [NSThread sleepForTimeInterval:0.25];
                if ([NSDate timeIntervalSinceReferenceDate] - t0 > 140) { *why = @"SABR download too slow"; return nil; }
            }
            NSLog(@"[TubeReplacer] SABR mux %@: downloaded in %.0fs", videoID, [NSDate timeIntervalSinceReferenceDate] - t0);
            NSMutableArray *vs = [NSMutableArray array], *as = [NSMutableArray array];
            for (NSUInteger i = 1; i <= nv; i++) [vs addObject:V.segmentData[@(i)]];
            for (NSUInteger i = 1; i <= na; i++) [as addObject:A.segmentData[@(i)]];
            NSDictionary *r = @{ @"vinit": V.rawHeader ?: [NSData data], @"vsegs": vs, @"ainit": A.rawHeader ?: [NSData data], @"asegs": as };
            return r;
        });
        // the stream is released once the job is over
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            [NSThread sleepForTimeInterval:200];
            [stream cleanup];
            [stream release];
        });
        if (!url) return nil;
        int h = cap > 0 ? cap : 1080;
        NSDictionary *entry = TRMuxedEntry(@{ @"height": @(h), @"width": @(h * 16 / 9), @"bitrate": @0, @"mimeType": @"video/mp4; codecs=\"avc1.64001F\"" },
                                           @{ @"bitrate": @0 }, url, 0);
        @synchronized (TRSabrMuxEntries()) {
            if ([TRSabrMuxEntries() count] > 3) [TRSabrMuxEntries() removeAllObjects];
            TRSabrMuxEntries()[videoID] = entry;
        }
        NSLog(@"[TubeReplacer] SABR mux: %@ downloading in the background -> %@", videoID, url);
        // answer the player request only once the file exists (else the app errors out while the download is still running)
        int st = TRMuxJobWait(url, 28);
        if (st != 1) {
            NSLog(@"[TubeReplacer] SABR mux: %@ not ready in time (%@), keeping 360p for now", videoID, st < 0 ? @"failed" : @"still downloading");
            if (st < 0) @synchronized (TRSabrMuxEntries()) { [TRSabrMuxEntries() removeObjectForKey:videoID]; }
            // a retry finds the finished file in the cache
            return nil;
        }
        return entry;
    } @catch (NSException *e) { NSLog(@"[TubeReplacer] SABR mux failed: %@", e); }
    return nil;
}

static BOOL TRAppHasHLS(void) {
    // the apps from 2.2.0 on (MLHLSProxy / MLRemoteHLSPlaylist / MLHLSRemotePlaylist) play an HLS master playlist; only 2.1.x only merges separate video/audio
    return NSClassFromString(@"MLHLSProxy") || NSClassFromString(@"MLRemoteHLSPlaylist") || NSClassFromString(@"MLHLSRemotePlaylist") ||
           ([NSClassFromString(@"MLMergedStreamHTTPResponse") class] == nil);
}

// Local mux: separate H.264 video + AAC audio merged into one progressive MP4 on 127.0.0.1 (what the old apps play as a normal muxed stream).
static NSDictionary *TRWithPot(NSDictionary *f, NSString *pot) {
    if (![pot length]) return f;
    NSMutableDictionary *m = [NSMutableDictionary dictionaryWithDictionary:f];
    NSString *enc = [pot stringByAddingPercentEscapesUsingEncoding:NSUTF8StringEncoding];
    enc = [enc stringByReplacingOccurrencesOfString:@"+" withString:@"%2B"];
    enc = [enc stringByReplacingOccurrencesOfString:@"/" withString:@"%2F"];
    enc = [enc stringByReplacingOccurrencesOfString:@"=" withString:@"%3D"];
    NSString *u = f[@"url"];
    m[@"url"] = [u stringByAppendingFormat:@"%@pot=%@", [u rangeOfString:@"?"].location == NSNotFound ? @"?" : @"&", enc];
    return m;
}

static NSDictionary *TRMuxedEntry(NSDictionary *v, NSDictionary *a, NSString *url, long long length) {
    int h = TRQualityOf(v);
    NSString *avc = @"avc1.64001F";
    NSRange cr = [v[@"mimeType"] rangeOfString:@"avc1."];
    if (cr.location != NSNotFound) {
        NSString *rest = [v[@"mimeType"] substringFromIndex:cr.location];
        avc = [[[[rest componentsSeparatedByString:@"\""] objectAtIndex:0] componentsSeparatedByString:@","] objectAtIndex:0];
    }
    // the apps drop a stream whose codecs string names an H.264 level above 4.0 (the 60 fps 720p / 1080p streams, itags 298 / 299:
    // avc1.64002A ...), so those qualities were missing from the menu; name level 4.0 at most (the stream itself plays the same)
    if ([avc length] == 11 && [avc hasPrefix:@"avc1."]) {
        unsigned lvl = 0; [[NSScanner scannerWithString:[avc substringFromIndex:9]] scanHexInt:&lvl];
        if (lvl > 0x28) avc = [[avc substringToIndex:9] stringByAppendingString:@"28"];
    }
    // 10.x names a stream's quality from its itag (-[MLStream init...] table: 17/91 144p, 36/92 240p, 18/93 360p, 62/94 480p,
    // 22/95 720p, 96 1080p); 37 and 59 are not in it, so those entries were left out of the quality menu
    int itag = majorVersion() == 10 ? (h >= 1080 ? 96 : (h >= 720 ? 22 : (h >= 480 ? 94 : (h >= 360 ? 93 : (h >= 240 ? 92 : 91)))))
                                    : (h >= 1080 ? 37 : (h >= 720 ? 22 : (h >= 480 ? 59 : (h >= 360 ? 18 : (h >= 240 ? 36 : 17)))));
    return @{ @"url": url, @"itag": @(itag),
              @"mimeType": [NSString stringWithFormat:@"video/mp4; codecs=\"%@, mp4a.40.2\"", avc],
              @"width": v[@"width"] ?: @0, @"height": v[@"height"] ?: @(h),
              @"bitrate": @([v[@"bitrate"] intValue] + [a[@"bitrate"] intValue]),
              @"contentLength": @(length), @"quality": TRQualityName(h), @"trFps": @(TRFpsOf(v)), // (not "fps": the bridge would set the format's fps and 13.x then drops 60 fps HD)
              @"qualityLabel": [NSString stringWithFormat:@"%dp", h] }; // plain "720p" (the frame rate is the setting's choice)
}

// Muxed HD formats (best first), or nil. The best one is built now (proving the links last past the first minute); the others are built when picked.
static NSArray *TRMuxedHDEx(NSString *videoID, NSDictionary *primary, NSString *mediaUA, BOOL allowPot);
static NSArray *TRMuxedHD(NSString *videoID, NSDictionary *primary) { return TRMuxedHDEx(videoID, primary, nil, YES); }
static NSArray *TRMuxedHDEx(NSString *videoID, NSDictionary *primary, NSString *mediaUA, BOOL allowPot) {
    @try {
        if ([TRJSONUtils boolFromJSON:primary keyPath:@"videoDetails.isLive"]) return nil;
        NSArray *vs = TRAdaptiveVideo(primary), *as = TRAdaptiveAudio(primary);
        NSMutableArray *cands = [NSMutableArray array];
        NSMutableSet *seen = [NSMutableSet set];
        int minH = majorVersion() == 10 ? 144 : 480; // 10.x: every quality in the menu (its own muxed 360p may be missing)
        for (NSDictionary *f in vs) { NSNumber *q = @(TRQualityOf(f)); if ([q intValue] >= minH && ![seen containsObject:q]) { [seen addObject:q]; [cands addObject:f]; } }
        if (![cands count] || ![as count]) { NSLog(@"[TubeReplacer] mux: no HD adaptive streams for %@ (video %lu, audio %lu)", videoID, (unsigned long)[vs count], (unsigned long)[as count]); return nil; }
        NSString *ua = mediaUA ?: [YoutubeClientType androidClient].useragent;
        NSString *pot = nil;
        BOOL potTried = !allowPot;
        for (NSUInteger i = 0; i < [cands count] && i < 3; i++) {
            NSDictionary *v = TRWithPot(cands[i], pot), *a = TRWithPot(as[0], pot);
            NSString *why = nil;
            NSDictionary *r = TRMuxCreate(v, a, ua, &why);
            if (!r && !potTried && [why rangeOfString:@"403"].location != NSNotFound) {
                // YouTube serves these links for the first minute only without a PO token
                potTried = YES;
                @try {
                    TRPOTokenSolver *solver = [TRPOTokenSolver sharedInstance];
                    if ([solver respondsToSelector:@selector(mintPOTokenOrColdStart:)]) pot = [solver mintPOTokenOrColdStart:videoID];
                } @catch (NSException *e) {}
                NSLog(@"[TubeReplacer] mux: links refused for %@, retrying with a PO token (%@)", videoID, [pot length] ? @"minted" : @"none");
                if ([pot length]) {
                    v = TRWithPot(cands[i], pot); a = TRWithPot(as[0], pot);
                    r = TRMuxCreate(v, a, ua, &why);
                }
            }
            if (!r) { NSLog(@"[TubeReplacer] mux: %dp failed for %@: %@", [v[@"height"] intValue], videoID, why); continue; }
            NSLog(@"[TubeReplacer] mux: %dp ready for %@ (%@ bytes%@)", [v[@"height"] intValue], videoID, r[@"length"], pot ? @", with PO token" : @"");
            NSMutableArray *out = [NSMutableArray arrayWithObject:TRMuxedEntry(v, a, r[@"url"], [r[@"length"] longLongValue])];
            for (NSUInteger j = i + 1; j < [cands count] && [out count] < (majorVersion() == 10 ? 6 : 3); j++) {
                NSDictionary *v2 = TRWithPot(cands[j], pot);
                NSString *lazy = TRMuxLazyURL(v2, a, ua);
                long long est = [cands[j][@"contentLength"] longLongValue] + [as[0][@"contentLength"] longLongValue];
                if (lazy) [out addObject:TRMuxedEntry(v2, a, lazy, est)];
            }
            return out;
        }
    } @catch (NSException *e) { NSLog(@"[TubeReplacer] mux: exception %@", e); }
    return nil;
}

// Finds HD streams and calls done with their player JSON, or nil when there are none / they do not play.
// Tries the primary response, then the other clients in turn; each candidate's streams are probed first.
static void TRTryHDClient(NSString *videoID, NSArray *clients, NSUInteger index, NSDictionary *candidate, NSString *ua, void (^done)(NSDictionary *hd));
static void TRFetchHDFallback(NSString *videoID, NSDictionary *primary, void (^done)(NSDictionary *hd));
// ---- TubeX 1.1.4's InnerTube calls, byte for byte (TXInnertube +contextForClient: / +call:body:client:token:completion:) ----
// clients: 1 = WEB, 5 = IOS, 7 = TVHTML5, 3 = ANDROID, 101 = VISIONOS
#pragma mark - Original audio (not the dubbed tracks)

// YouTube's auto-dubbed / translated audio tracks: the apps can't choose a track, and they took the first one (a dubbed
// language). The audio track's name, id and link say which is the original.
static NSString *TRAudioTags(NSDictionary *f) {
    NSMutableString *s = [NSMutableString string];
    id at = f[@"audioTrack"];
    if ([at isKindOfClass:[NSDictionary class]]) for (NSString *k in @[@"displayName", @"id"]) { id v = at[k]; if ([v isKindOfClass:[NSString class]]) [s appendFormat:@" %@", v]; }
    id u = f[@"url"];
    if ([u isKindOfClass:[NSString class]]) [s appendFormat:@" %@", [u stringByReplacingOccurrencesOfString:@"%3D" withString:@"="]];
    id x = f[@"xtags"];
    if ([x isKindOfClass:[NSString class]]) [s appendFormat:@" %@", x];
    return [s lowercaseString];
}
static BOOL TRAudioIsOriginal(NSDictionary *f) {
    NSString *t = TRAudioTags(f);
    return [t rangeOfString:@"acont=original"].location != NSNotFound || [t rangeOfString:@"original"].location != NSNotFound;
}
static BOOL TRAudioIsDubbed(NSDictionary *f) {
    id ad = f[@"isAutoDubbed"];
    if ([ad respondsToSelector:@selector(boolValue)] && [ad boolValue]) return YES;
    NSString *t = TRAudioTags(f);
    return [t rangeOfString:@"acont=dubbed"].location != NSNotFound || [t rangeOfString:@"dubbed"].location != NSNotFound
        || [t rangeOfString:@"acont=descriptive"].location != NSNotFound || [t rangeOfString:@"acont=secondary"].location != NSNotFound;
}
// a player answer with only the original audio among its adaptive audio streams (as it is when there are no others)
NSDictionary *TRPreferOriginalAudio(NSDictionary *j) {
    if (![j isKindOfClass:[NSDictionary class]]) return j;
    NSArray *af = [TRJSONUtils arrayFromJSON:j keyPath:@"streamingData.adaptiveFormats"];
    if (![af count]) return j;
    BOOL anyOriginal = NO, anyDubbed = NO;
    for (NSDictionary *f in af) {
        if (![f isKindOfClass:[NSDictionary class]] || ![[f[@"mimeType"] description] hasPrefix:@"audio/"] || ![f[@"audioTrack"] isKindOfClass:[NSDictionary class]]) continue;
        if (TRAudioIsOriginal(f)) anyOriginal = YES;
        else if (TRAudioIsDubbed(f)) anyDubbed = YES;
    }
    if (!anyOriginal && !anyDubbed) return j;
    NSMutableArray *kept = [NSMutableArray array];
    NSUInteger dropped = 0;
    for (NSDictionary *f in af) {
        if ([f isKindOfClass:[NSDictionary class]] && [[f[@"mimeType"] description] hasPrefix:@"audio/"] && [f[@"audioTrack"] isKindOfClass:[NSDictionary class]]) {
            if (anyOriginal ? !TRAudioIsOriginal(f) : TRAudioIsDubbed(f)) { dropped++; continue; }
        }
        [kept addObject:f];
    }
    if (!dropped) return j;
    NSMutableDictionary *m = [[j mutableCopy] autorelease];
    NSMutableDictionary *sd = [[j[@"streamingData"] mutableCopy] autorelease];
    sd[@"adaptiveFormats"] = kept;
    m[@"streamingData"] = sd;
    NSLog(@"[TubeReplacer] audio: %@ kept the original audio, %lu dubbed / other-language stream(s) dropped", [TRJSONUtils stringFromJSON:j keyPath:@"videoDetails.videoId"] ?: @"video", (unsigned long)dropped);
    return m;
}
// YouTube's HLS list with its dubbed audio renditions left out (the original made the default), served on 127.0.0.1;
// the list as it is when it has no dubbed ones. Synchronous: off the main thread.
NSString *TROriginalAudioHLS(NSString *url, NSString *ua) {
    if (![url length] || [url hasPrefix:@"http://127.0.0.1"] || [NSThread isMainThread]) return url;
    @try {
        NSInteger code = 0;
        NSData *d = TRSyncGET(url, ua, nil, &code);
        NSString *text = d ? [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] autorelease] : nil;
        if (code != 200 || ![text hasPrefix:@"#EXTM3U"]) return url;
        NSString *norm = [[[[text stringByReplacingOccurrencesOfString:@"%253D" withString:@"="] stringByReplacingOccurrencesOfString:@"%3D" withString:@"="]
                           stringByReplacingOccurrencesOfString:@"%3d" withString:@"="] lowercaseString];
        BOOL hasOriginal = [norm rangeOfString:@"acont=original"].location != NSNotFound;
        BOOL hasDubbed = [norm rangeOfString:@"acont=dubbed"].location != NSNotFound;
        static int logged = 0;
        if (logged++ <= 5) NSLog(@"[TubeReplacer] audio: HLS list has %lu audio rendition(s), original=%d dubbed=%d", (unsigned long)([[norm componentsSeparatedByString:@"type=audio"] count] - 1), hasOriginal, hasDubbed);
        if (!hasOriginal || !hasDubbed) return url;
        NSMutableString *out = [NSMutableString string];
        NSUInteger dropped = 0;
        for (NSString *raw in [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
            NSString *line = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if (![line length]) continue;
            if ([line hasPrefix:@"#EXT-X-MEDIA:"]) {
                NSString *n = [[[[line stringByReplacingOccurrencesOfString:@"%253D" withString:@"="] stringByReplacingOccurrencesOfString:@"%3D" withString:@"="]
                                stringByReplacingOccurrencesOfString:@"%3d" withString:@"="] lowercaseString];
                if ([n rangeOfString:@"type=audio"].location != NSNotFound) {
                    if ([n rangeOfString:@"acont=original"].location != NSNotFound) {
                        line = [[line stringByReplacingOccurrencesOfString:@"DEFAULT=NO" withString:@"DEFAULT=YES"] stringByReplacingOccurrencesOfString:@"AUTOSELECT=NO" withString:@"AUTOSELECT=YES"];
                    } else if ([n rangeOfString:@"acont="].location != NSNotFound) { dropped++; continue; }
                }
                // the served copy lives on 127.0.0.1: its links have to be absolute
                NSRange r = [line rangeOfString:@"URI=\""];
                if (r.location != NSNotFound) {
                    NSUInteger st = NSMaxRange(r);
                    NSRange e = [line rangeOfString:@"\"" options:0 range:NSMakeRange(st, [line length] - st)];
                    if (e.location != NSNotFound) {
                        NSString *ref = [line substringWithRange:NSMakeRange(st, e.location - st)];
                        line = [line stringByReplacingCharactersInRange:NSMakeRange(st, e.location - st) withString:TRAbsURL(url, ref)];
                    }
                }
                [out appendFormat:@"%@\n", line];
            } else if ([line hasPrefix:@"#"]) {
                [out appendFormat:@"%@\n", line];
            } else {
                [out appendFormat:@"%@\n", TRAbsURL(url, [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]])];
            }
        }
        NSString *served = TRServeText(@"m3u8", @"application/vnd.apple.mpegurl", out);
        NSLog(@"[TubeReplacer] audio: HLS list without %lu dubbed rendition(s) -> %@", (unsigned long)dropped, served ?: @"(not served)");
        return served ?: url;
    } @catch (NSException *e) {
        NSLog(@"[TubeReplacer] audio: HLS rewrite failed %@", e);
    }
    return url;
}

static NSString *TRTXLang(void) { NSString *l = [[NSLocale preferredLanguages] firstObject]; return [l length] >= 2 ? [l substringToIndex:2] : @"en"; }
static NSString *TRTXRegion(void) { NSString *r = [[NSLocale currentLocale] objectForKey:NSLocaleCountryCode]; return [r length] ? r : @"US"; }

// The devices TubeX speaks as: a different one for each video (picked in TRFetchPlayerJSON), so YouTube doesn't see one
// device asking for everything
static const struct { NSString *model, *version, *uaVersion; } kTRTXIOSDevices[] = {
    { @"iPhone16,2", @"18.3.2.22D82", @"18_3_2" }, { @"iPhone16,1", @"18.1.1.22B91", @"18_1_1" }, { @"iPhone15,3", @"17.6.1.21G93", @"17_6_1" },
    { @"iPhone17,1", @"18.2.1.22C161", @"18_2_1" }, { @"iPhone15,2", @"18.0.22A3354", @"18_0" }, { @"iPhone14,5", @"17.5.1.21F90", @"17_5_1" },
};
static NSString *const kTRTXTizen[] = { @"6.0", @"5.5", @"6.5" };
static const struct { NSString *os, *safari; } kTRTXVisionOS[] = {
    { @"1.0.21N305", @"17.4" }, { @"1.1.21O211", @"17.4" }, { @"1.2.21O589", @"17.5" }, { @"2.0.22N320", @"18.0" },
};
static const struct { NSString *version, *sdk; } kTRTXAndroid[] = { { @"11", @"30" }, { @"12", @"31" }, { @"13", @"33" }, { @"14", @"34" } };
static int gTRTXIOS = 0, gTRTXVision = 0, gTRTXAndroid = 0, gTRTXTV = 0;
static void TRTXPickDevice(void) {
    @synchronized ([TRJSONUtils class]) {
        gTRTXIOS = arc4random() % 6;
        gTRTXVision = arc4random() & 3;
        gTRTXAndroid = arc4random() & 3;
        gTRTXTV = arc4random() % 3;
    }
}

// client ids: 1 web, 3 android, 5 iOS, 7 TV (Samsung), 92 the creator app (IOS_PRODUCER), 101 visionOS
static NSDictionary *TRTXClient(int c) {
    NSMutableDictionary *m = [NSMutableDictionary dictionaryWithObjectsAndKeys:TRTXLang(), @"hl", TRTXRegion(), @"gl", nil];
    int ios, vision, android, tv;
    @synchronized ([TRJSONUtils class]) { ios = gTRTXIOS; vision = gTRTXVision; android = gTRTXAndroid; tv = gTRTXTV; }
    switch (c) {
        case 5: [m addEntriesFromDictionary:@{ @"clientName": @"IOS", @"clientVersion": @"20.10.4", @"deviceMake": @"Apple", @"deviceModel": kTRTXIOSDevices[ios].model, @"osName": @"iPhone", @"osVersion": kTRTXIOSDevices[ios].version }]; break;
        case 7: [m addEntriesFromDictionary:@{ @"clientName": @"TVHTML5", @"clientVersion": @"7.20250209.19.00", @"platform": @"TV", @"deviceMake": @"Samsung", @"deviceModel": @"SmartTV", @"osName": @"Tizen", @"osVersion": kTRTXTizen[tv] }]; break;
        case 92: [m addEntriesFromDictionary:@{ @"clientName": @"IOS_PRODUCER", @"clientVersion": @"0.147.945", @"platform": @"MOBILE", @"deviceMake": @"Apple", @"deviceModel": @"iPhone16,2", @"osName": @"iPhone", @"osVersion": @"18.3.2.22D82" }]; break;
        case 101: [m addEntriesFromDictionary:@{ @"clientName": @"VISIONOS", @"clientVersion": @"0.1", @"deviceMake": @"Apple", @"deviceModel": @"RealityDevice14,1", @"osName": @"visionOS", @"osVersion": kTRTXVisionOS[vision].os }]; break;
        case 3: [m addEntriesFromDictionary:@{ @"clientName": @"ANDROID", @"clientVersion": @"20.10.38", @"androidSdkVersion": @([kTRTXAndroid[android].sdk intValue]), @"osName": @"Android", @"osVersion": kTRTXAndroid[android].version }]; break;
        default: [m addEntriesFromDictionary:@{ @"clientName": @"WEB", @"clientVersion": @"2.20250312.04.00" }]; break;
    }
    return m;
}
static NSString *TRTXUserAgent(int c) {
    int ios, vision, android, tv;
    @synchronized ([TRJSONUtils class]) { ios = gTRTXIOS; vision = gTRTXVision; android = gTRTXAndroid; tv = gTRTXTV; }
    switch (c) {
        case 7: return [NSString stringWithFormat:@"Mozilla/5.0 (SMART-TV; Linux; Tizen %@) AppleWebKit/537.36 (KHTML, like Gecko) SamsungBrowser/4.0 Chrome/76.0.3809.146 TV Safari/537.36", kTRTXTizen[tv]];
        case 5: return [NSString stringWithFormat:@"com.google.ios.youtube/20.10.4 (%@; U; CPU iOS %@ like Mac OS X;)", kTRTXIOSDevices[ios].model, kTRTXIOSDevices[ios].uaVersion];
        case 92: return @"com.google.ios.youtubeproducer/0.147.945 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)";
        case 3: return [NSString stringWithFormat:@"com.google.android.youtube/20.10.38 (Linux; U; Android %@) gzip", kTRTXAndroid[android].version];
        case 101: return [NSString stringWithFormat:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/%@ Safari/605.1.15", kTRTXVisionOS[vision].safari];
        default: return @"Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36";
    }
}
static NSDictionary *TRTXCallHost(NSString *endpoint, NSDictionary *body, int c, NSString *host);
static NSDictionary *TRTXCall(NSString *endpoint, NSDictionary *body, int c) { return TRTXCallHost(endpoint, body, c, nil); }
// host: nil = www.youtube.com; "youtubei.googleapis.com" is the apps' own API host. Sent through the tweak's own TLS
// (common/tls), as TubeX does; the system's networking when that can't be used.
static NSDictionary *TRTXCallHost(NSString *endpoint, NSDictionary *body, int c, NSString *host) {
    NSMutableDictionary *client = [[TRTXClient(c) mutableCopy] autorelease];
    NSString *vd = nil; @synchronized ([TRJSONUtils class]) { vd = [[gTRTXVisitor retain] autorelease]; }
    if ([vd length]) client[@"visitorData"] = vd;
    NSMutableDictionary *b = [NSMutableDictionary dictionaryWithDictionary:body ?: @{}];
    b[@"context"] = @{ @"client": client };
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"https://%@/youtubei/v1/%@?prettyPrint=false", host ?: @"www.youtube.com", endpoint]]
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20.0];
    [req setHTTPMethod:@"POST"];
    [req setHTTPBody:[TRJSONClass() dataWithJSONObject:b options:0 error:nil]];
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:TRTXUserAgent(c) forHTTPHeaderField:@"User-Agent"];
    [req setValue:[NSString stringWithFormat:@"%d", c] forHTTPHeaderField:@"X-YouTube-Client-Name"];
    [req setValue:client[@"clientVersion"] forHTTPHeaderField:@"X-YouTube-Client-Version"];
    [req setValue:@"https://www.youtube.com" forHTTPHeaderField:@"Origin"];
    [req setValue:TRTXLang() forHTTPHeaderField:@"Accept-Language"];
    if ([vd length]) [req setValue:vd forHTTPHeaderField:@"X-Goog-Visitor-Id"];
    NSData *d = nil;
    if (TRTLSAvailable()) {
        NSInteger st = 0; NSString *err = nil;
        d = TRTLSRequest(@"POST", [req URL], [req allHTTPHeaderFields], [req HTTPBody], 20, &st, NULL, &err);
        if (!d) NSLog(@"[TubeReplacer] TubeX request %@ (client %d): own TLS failed (%@), using the system's", endpoint, c, err ?: @"?");
    }
    if (!d) {
        [req setHTTPShouldHandleCookies:NO];
        NSHTTPURLResponse *resp = nil;
        d = [NSURLConnection sendSynchronousRequest:req returningResponse:&resp error:nil];
    }
    id j = d ? [TRJSONClass() JSONObjectWithData:d options:0 error:nil] : nil;
    if (![j isKindOfClass:[NSDictionary class]]) return nil;
    NSString *nv = [TRJSONUtils stringFromJSON:j keyPath:@"responseContext.visitorData"];
    if ([nv length]) @synchronized ([TRJSONUtils class]) { if (![gTRTXVisitor isEqualToString:nv]) { [gTRTXVisitor release]; gTRTXVisitor = [nv copy]; } }
    if ([endpoint isEqualToString:@"player"]) j = TRPreferOriginalAudio(j);
    return j;
}
// +ensureVisitorData: - an anonymous visitor id from visitor_id before the first call
static void TRTXEnsureVisitor(void) {
    BOOL have; @synchronized ([TRJSONUtils class]) { have = [gTRTXVisitor length] > 0; }
    if (have) return;
    TRTXCall(@"visitor_id", @{}, 1);
    @synchronized ([TRJSONUtils class]) { NSLog(@"[TubeReplacer] TubeX visitor: %@", [gTRTXVisitor length] ? @"got one" : @"none"); }
}

// Answers already had: a playable one is used again for 2 minutes; a refusal that came twice is believed for 90 s
// (the TubeX round and the HD / captions lookups ask the same clients for the same video)
static NSMutableDictionary *gTRTXAnswers = nil;
static BOOL TRTXRecall(NSString *videoID, int c, NSDictionary **out) {
    BOOL hit = NO;
    @synchronized ([NSNull class]) {
        NSDictionary *e = gTRTXAnswers[[NSString stringWithFormat:@"%@|%d", videoID, c]];
        if (e) {
            NSDictionary *j = e[@"j"] == [NSNull null] ? nil : e[@"j"];
            NSTimeInterval age = [NSDate timeIntervalSinceReferenceDate] - [e[@"t"] doubleValue];
            if (j && TRPlayable(j)) {
                if (age < 120) { *out = [[j retain] autorelease]; hit = YES; }
            } else if (age < 90 && [e[@"n"] intValue] >= 2) { *out = [[j retain] autorelease]; hit = YES; }
        }
    }
    return hit;
}
static void TRTXRemember(NSString *videoID, int c, NSDictionary *j) {
    if (![videoID length]) return;
    @synchronized ([NSNull class]) {
        if (!gTRTXAnswers) gTRTXAnswers = [[NSMutableDictionary alloc] init];
        NSString *key = [NSString stringWithFormat:@"%@|%d", videoID, c];
        NSDictionary *old = gTRTXAnswers[key];
        int n = 1;
        if (old) {
            NSDictionary *oj = old[@"j"] == [NSNull null] ? nil : old[@"j"];
            if (!TRPlayable(oj)) n = [old[@"n"] intValue] + 1;
        }
        gTRTXAnswers[key] = @{ @"j": j ?: (id)[NSNull null], @"t": @([NSDate timeIntervalSinceReferenceDate]), @"n": @(n) };
        // plain stream links (not the TV's ciphered ones): the local HD stream can use this answer
        if (c != 7 && c != 1 && TRPlayable(j)) TRMuxRememberPlayer(videoID, j, TRTXUserAgent(c));
        if ([gTRTXAnswers count] > 80) {
            NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
            for (NSString *k in [gTRTXAnswers allKeys]) if (now - [gTRTXAnswers[k][@"t"] doubleValue] > 180) [gTRTXAnswers removeObjectForKey:k];
        }
    }
}
// +player:client:completion:
static NSDictionary *TRTXPlayer(NSString *videoID, int c) {
    NSDictionary *j = nil;
    if (TRTXRecall(videoID, c, &j)) return j;
    TRTXEnsureVisitor();
    j = TRTXCall(@"player", @{ @"videoId": videoID, @"contentCheckOk": @YES, @"racyCheckOk": @YES }, c);
    TRTXRemember(videoID, c, j);
    NSLog(@"[TubeReplacer] TubeX player %@ client %d: %@ (%@) adaptive=%lu hls=%@", videoID, c,
          [TRJSONUtils stringFromJSON:j keyPath:@"playabilityStatus.status"] ?: @"no answer", [TRJSONUtils stringFromJSON:j keyPath:@"playabilityStatus.reason"] ?: @"-",
          (unsigned long)[[TRJSONUtils arrayFromJSON:j keyPath:@"streamingData.adaptiveFormats"] count], [TRJSONUtils stringFromJSON:j keyPath:@"streamingData.hlsManifestUrl"] ? @"yes" : @"no");
    return j;
}
// the same for the other tweaks' files (captions.x, innertube.x): one answer per video and client for 2 minutes
static NSMutableDictionary *gTRTXShared = nil;
NSDictionary *TRTXPlayerShared(NSString *videoID, int c) {
    NSString *key = [NSString stringWithFormat:@"%@|%d", videoID, c];
    @synchronized ([NSCalendar class]) {
        if (!gTRTXShared) gTRTXShared = [[NSMutableDictionary alloc] init];
        NSDictionary *e = gTRTXShared[key];
        if (e && [[NSDate date] timeIntervalSinceDate:e[@"t"]] < 120) return [[e[@"j"] retain] autorelease];
    }
    NSDictionary *j = TRTXPlayer(videoID, c);
    if (j) @synchronized ([NSCalendar class]) {
        if ([gTRTXShared count] > 30) [gTRTXShared removeAllObjects];
        gTRTXShared[key] = @{ @"t": [NSDate date], @"j": j };
    }
    return j;
}

// Two videos in a row where every client was refused as a bot: for 4 minutes the TubeX round is skipped (it only adds
// waiting) and the other clients are asked straight away
static int gTRTXBotVideos = 0;
static NSTimeInterval gTRTXBotSince = 0;
static BOOL TRTXBotMode(void) {
    BOOL on = NO;
    @synchronized ([NSNull class]) {
        if (gTRTXBotVideos >= 2) {
            if ([NSDate timeIntervalSinceReferenceDate] - gTRTXBotSince < 240) on = YES;
            else gTRTXBotVideos = 0;
        }
    }
    return on;
}
static void TRTXNoteRound(BOOL allBot) {
    @synchronized ([NSNull class]) {
        if (!allBot) { gTRTXBotVideos = 0; return; }
        if (gTRTXBotVideos == 0) gTRTXBotSince = [NSDate timeIntervalSinceReferenceDate];
        gTRTXBotVideos++;
        if (gTRTXBotVideos == 2) gTRTXBotSince = [NSDate timeIntervalSinceReferenceDate];
    }
}

// "Sign in to confirm you're not a bot" for every client (seen on iOS 4.3, whose old TLS handshake looks unlike any
// current client): ask again with a visitor id first, as each client, on www.youtube.com and on youtubei.googleapis.com
// the web answer's stream links: a ciphered one (signatureCipher) or one with an "n" to transform, made playable by the
// challenge solver; a mutable copy all the way down
static NSMutableDictionary *TRDecipherStreams(NSDictionary *j) {
    NSData *raw = j ? [TRJSONClass() dataWithJSONObject:j options:0 error:nil] : nil;
    id m = raw ? [TRJSONClass() JSONObjectWithData:raw options:NSJSONReadingMutableContainers error:nil] : nil;
    if (![m isKindOfClass:[NSMutableDictionary class]]) return [NSMutableDictionary dictionaryWithDictionary:j ?: @{}];
    TRPOTokenSolver *solver = [TRPOTokenSolver sharedInstance];
    int ok = 0, failed = 0;
    for (NSString *k in @[@"formats", @"adaptiveFormats"]) {
        id list = [m[@"streamingData"] isKindOfClass:[NSDictionary class]] ? m[@"streamingData"][k] : nil;
        for (NSMutableDictionary *f in ([list isKindOfClass:[NSArray class]] ? list : @[])) {
            if (![f isKindOfClass:[NSMutableDictionary class]]) continue;
            NSString *cipher = f[@"signatureCipher"] ?: f[@"cipher"];
            NSString *url = f[@"url"];
            if (![url length] && ![cipher length]) continue;
            @try {
                NSString *d = [solver decipherUrl:url signatureCipher:cipher];
                if ([d length]) { f[@"url"] = d; [f removeObjectForKey:@"signatureCipher"]; [f removeObjectForKey:@"cipher"]; ok++; }
                else failed++;
            } @catch (NSException *e) { failed++; }
        }
    }
    NSLog(@"[TubeReplacer] player: deciphered %d stream link(s)%@", ok, failed ? [NSString stringWithFormat:@", %d failed", failed] : @"");
    return m;
}
static NSDictionary *TRBotCheckFallback(NSString *videoID) {
    @synchronized ([TRJSONUtils class]) { [gTRTXVisitor release]; gTRTXVisitor = nil; }
    TRTXEnsureVisitor();
    for (NSString *host in @[@"youtubei.googleapis.com", @"www.youtube.com"]) {
        for (NSNumber *cn in @[@3, @5, @101, @7]) {
            int c = [cn intValue];
            NSDictionary *j = TRTXCallHost(@"player", @{ @"videoId": videoID, @"contentCheckOk": @YES, @"racyCheckOk": @YES }, c, host);
            NSString *st = [TRJSONUtils stringFromJSON:j keyPath:@"playabilityStatus.status"];
            NSLog(@"[TubeReplacer] player bot-check fallback %@ client %d on %@: %@ (%@)", videoID, c, host, st ?: @"no answer",
                  [TRJSONUtils stringFromJSON:j keyPath:@"playabilityStatus.reason"] ?: @"-");
            if (j && TRPlayable(j)) {
                NSMutableDictionary *m = [NSMutableDictionary dictionaryWithDictionary:j];
                id sd = j[@"streamingData"];
                if ([sd isKindOfClass:[NSDictionary class]]) {
                    // the proxy rewrites the stream links in place: a mutable copy all the way down
                    NSData *raw = [NSJSONSerialization dataWithJSONObject:sd options:0 error:nil];
                    id msd = raw ? [NSJSONSerialization JSONObjectWithData:raw options:NSJSONReadingMutableContainers error:nil] : nil;
                    if (msd) m[@"streamingData"] = msd;
                }
                YoutubeClientType *ct = c == 3 ? [YoutubeClientType androidClient] : c == 5 ? [YoutubeClientType iosClient] : c == 101 ? [YoutubeClientType visionOSClient] : [YoutubeClientType tvEmbeddedClient];
                ct.useragent = TRTXUserAgent(c);
                TRProxyFormats(m, videoID, ct, NO);
                return m;
            }
        }
    }
    // last: the web client, signed in when possible, with a PO token, its ciphered links deciphered here
    @try {
        YoutubeClientType *wc = [YoutubeClientType webClient];
        NSString *pot = nil;
        TRPOTokenSolver *solver = [TRPOTokenSolver sharedInstance];
        if ([solver respondsToSelector:@selector(mintPOTokenOrColdStart:)]) pot = [solver mintPOTokenOrColdStart:videoID];
        NSNumber *sts = TRSignatureTimestamp();
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/player?prettyPrint=false"]
                                                           cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20.0];
        [req setHTTPMethod:@"POST"];
        [req setHTTPBody:[TRRequestBuilder playerBodyWithVideoId:videoID poToken:pot ?: @"" signatureTimestamp:sts client:wc]];
        [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        if (wc.useragent) [req setValue:wc.useragent forHTTPHeaderField:@"User-Agent"];
        [req setValue:@"https://www.youtube.com" forHTTPHeaderField:@"Origin"];
        [req setValue:@"1" forHTTPHeaderField:@"X-YouTube-Client-Name"];
        [req setValue:wc.version forHTTPHeaderField:@"X-YouTube-Client-Version"];
        BOOL signedIn = TRAuthorizeRequestExt(req);
        if (!signedIn) [req setURL:[NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/player?prettyPrint=false&noauth=1"]];
        NSHTTPURLResponse *resp = nil;
        NSData *d = [NSURLConnection sendSynchronousRequest:req returningResponse:&resp error:nil];
        id j = d ? [TRJSONClass() JSONObjectWithData:d options:0 error:nil] : nil;
        if (![j isKindOfClass:[NSDictionary class]]) j = nil;
        NSString *st = [TRJSONUtils stringFromJSON:j keyPath:@"playabilityStatus.status"];
        NSLog(@"[TubeReplacer] player web fallback %@ (%@, potoken=%@ sts=%@): http=%ld %@ (%@) hls=%@", videoID, signedIn ? @"signed in" : @"signed out", [pot length] ? @"yes" : @"no",
              sts ?: @"-", (long)[resp statusCode], st ?: @"no answer", [TRJSONUtils stringFromJSON:j keyPath:@"playabilityStatus.reason"] ?: @"-",
              [[TRJSONUtils stringFromJSON:j keyPath:@"streamingData.hlsManifestUrl"] length] ? @"yes" : @"no");
        if ([st isEqualToString:@"OK"]) {
            NSMutableDictionary *m = TRDecipherStreams(j);
            NSMutableDictionary *sd = [m[@"streamingData"] isKindOfClass:[NSMutableDictionary class]] ? m[@"streamingData"] : nil;
            if (sd && [pot length]) {
                // GVS wants the PO token on each link
                for (NSString *k in @[@"formats", @"adaptiveFormats"]) {
                    for (NSMutableDictionary *f in ([sd[k] isKindOfClass:[NSArray class]] ? sd[k] : @[])) {
                        if (![f isKindOfClass:[NSMutableDictionary class]] || ![f[@"url"] isKindOfClass:[NSString class]]) continue;
                        if ([f[@"url"] rangeOfString:@"&pot="].location == NSNotFound) f[@"url"] = [f[@"url"] stringByAppendingFormat:@"&pot=%@", [pot stringByAddingPercentEscapesUsingEncoding:NSUTF8StringEncoding]];
                    }
                }
            }
            [sd removeObjectForKey:@"serverAbrStreamingUrl"];
            if (TRPlayable(m)) {
                TRProxyFormats(m, videoID, wc, signedIn);
                NSLog(@"[TubeReplacer] player web fallback %@: deciphered links used", videoID);
                return m;
            }
        }
    } @catch (NSException *e) {}
    return nil;
}

// For the 1.x - 2.1 apps (getvideo.x): YouTube's own HLS stream list, the quick way to HD (playback starts at once, no
// local stream to prepare): the iOS client's master playlist, else the web one. nil when HD is off or there is none.
// Synchronous: call it off the main thread.
NSString *TRFetchFastHLS(NSString *videoID) {
    if (!TRHDEnabled() || ![videoID length]) return nil;
    NSDictionary *ij = TRTXPlayer(videoID, 5);
    NSString *hls = [TRJSONUtils stringFromJSON:ij keyPath:@"streamingData.hlsManifestUrl"];
    if ([hls length]) {
        NSInteger code = 0;
        NSData *md = TRSyncGET(hls, TRTXUserAgent(5), nil, &code);
        NSString *ms = md ? [[[NSString alloc] initWithData:md encoding:NSUTF8StringEncoding] autorelease] : nil;
        NSLog(@"[TubeReplacer] fast HLS %@: iOS master http=%ld (%lu bytes)", videoID, (long)code, (unsigned long)[md length]);
        if (code == 200 && [ms hasPrefix:@"#EXTM3U"]) return TROriginalAudioHLS(hls, TRTXUserAgent(5));
    } else NSLog(@"[TubeReplacer] fast HLS %@: iOS client gave no HLS (%@)", videoID, [TRJSONUtils stringFromJSON:ij keyPath:@"playabilityStatus.status"] ?: @"no answer");
    NSString *web = TRWebHLSForVideo(videoID);
    NSLog(@"[TubeReplacer] fast HLS %@: web %@", videoID, web ? @"ok" : @"none");
    return web;
}

// caption tracks for the apps that list them (14.x+): the visionOS / iOS answers carry the list when the web one has none
NSArray *TRTXCaptionTracks(NSString *videoID) {
    for (NSNumber *c in @[@101, @5]) {
        NSDictionary *j = TRTXPlayer(videoID, [c intValue]);
        NSArray *t = [TRJSONUtils arrayFromJSON:j keyPath:@"captions.playerCaptionsTracklistRenderer.captionTracks"];
        if ([t count]) { NSLog(@"[TubeReplacer] captions: %lu track(s) for %@ from client %@", (unsigned long)[t count], videoID, c); return t; }
    }
    return nil;
}

// the links of one caption track (language, auto-generated or not) as the other clients list it (the web answer's
// own link is refused for some videos)
NSArray *TRTXCaptionTrackURLs(NSString *videoID, NSString *lang, BOOL asr) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSNumber *cn in @[@5, @7, @3, @101]) {
        NSDictionary *j = TRTXPlayer(videoID, [cn intValue]);
        for (NSDictionary *t in [TRJSONUtils arrayFromJSON:j keyPath:@"captions.playerCaptionsTracklistRenderer.captionTracks"] ?: @[]) {
            if (![t isKindOfClass:[NSDictionary class]]) continue;
            NSString *u = t[@"baseUrl"];
            if (![u length]) continue;
            BOOL tasr = [[t[@"kind"] description] isEqualToString:@"asr"] || [[t[@"vssId"] description] hasPrefix:@"a."];
            if (tasr != asr) continue;
            if ([lang length] && ![[t[@"languageCode"] description] isEqualToString:lang]) continue;
            if ([u hasPrefix:@"/"]) u = [@"https://www.youtube.com" stringByAppendingString:u];
            if (![out containsObject:u]) [out addObject:u];
        }
    }
    return out;
}

// TubeX's way to HD (reverse engineered from TubeX 1.1.4): the visionOS client's adaptive links play to the end
// without a PO token; the video and audio fragments (found through each stream's sidx index) are joined locally.
// the qualities of YouTube's HLS list (H.264 only) that are not in `have` (quality*10 + 1 for 60 fps), as entries playing a
// one-quality playlist (that variant and its audio) served on 127.0.0.1
static NSArray *TRHLSExtraQualities(NSDictionary *j, NSMutableSet *have) {
    NSMutableArray *out = [NSMutableArray array];
    @try {
        NSString *master = [TRJSONUtils stringFromJSON:j keyPath:@"streamingData.hlsManifestUrl"];
        if (![master length]) return out;
        NSInteger code = 0;
        NSData *md = TRSyncGET(master, TRTXUserAgent(101), nil, &code);
        NSString *ms = md ? [[[NSString alloc] initWithData:md encoding:NSUTF8StringEncoding] autorelease] : nil;
        if (code != 200 || ![ms hasPrefix:@"#EXTM3U"]) { NSLog(@"[TubeReplacer] HD HLS list: http=%ld", (long)code); return out; }
        NSURL *base = [NSURL URLWithString:master];
        NSArray *lines = [ms componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
        NSMutableArray *media = [NSMutableArray array];
        for (NSString *l in lines) if ([l hasPrefix:@"#EXT-X-MEDIA:"]) {
            // the audio renditions, with absolute links
            NSRange u = [l rangeOfString:@"URI=\""];
            if (u.location != NSNotFound) {
                NSUInteger st = NSMaxRange(u); NSRange e = [l rangeOfString:@"\"" options:0 range:NSMakeRange(st, [l length] - st)];
                if (e.location != NSNotFound) {
                    NSString *uri = [l substringWithRange:NSMakeRange(st, e.location - st)];
                    NSString *abs = [[NSURL URLWithString:uri relativeToURL:base] absoluteString] ?: uri;
                    l = [l stringByReplacingCharactersInRange:NSMakeRange(st, e.location - st) withString:abs];
                }
            }
            [media addObject:l];
        }
        NSMutableDictionary *best = [NSMutableDictionary dictionary]; // key -> entry, the highest bandwidth of each
        NSMutableArray *found = [NSMutableArray array];
        for (NSUInteger i = 0; i + 1 < [lines count]; i++) {
            NSString *inf = lines[i];
            if (![inf hasPrefix:@"#EXT-X-STREAM-INF:"]) continue;
            NSString *uri = nil;
            for (NSUInteger k = i + 1; k < [lines count]; k++) { NSString *c = [lines[k] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]; if ([c length] && ![c hasPrefix:@"#"]) { uri = c; break; } }
            if (![uri length]) continue;
            NSString *(^attr)(NSString *) = ^NSString *(NSString *name) {
                NSRange r = [inf rangeOfString:[name stringByAppendingString:@"="]];
                if (r.location == NSNotFound) return nil;
                NSUInteger st = NSMaxRange(r);
                if (st < [inf length] && [inf characterAtIndex:st] == '"') { NSRange e = [inf rangeOfString:@"\"" options:0 range:NSMakeRange(st + 1, [inf length] - st - 1)]; return e.location == NSNotFound ? nil : [inf substringWithRange:NSMakeRange(st + 1, e.location - st - 1)]; }
                NSRange e = [inf rangeOfString:@"," options:0 range:NSMakeRange(st, [inf length] - st)];
                return [inf substringWithRange:NSMakeRange(st, (e.location == NSNotFound ? [inf length] : e.location) - st)];
            };
            NSString *codecs = attr(@"CODECS"), *res = attr(@"RESOLUTION");
            if ([codecs rangeOfString:@"avc1"].location == NSNotFound || ![res length]) continue;
            NSArray *wh = [res componentsSeparatedByString:@"x"];
            if ([wh count] != 2) continue;
            int w = [wh[0] intValue], h = [wh[1] intValue], fps = (int)lround([attr(@"FRAME-RATE") doubleValue]);
            int bw = [attr(@"BANDWIDTH") intValue];
            NSDictionary *probe = @{ @"width": @(w), @"height": @(h) };
            int q = TRQualityOf(probe);
            if (q != 144 && q != 240 && q != 360 && q != 480 && q != 720 && q != 1080) continue;
            if (q > MIN(1080, TRMaxHeight())) continue;
            NSNumber *key = @(q * 10);
            [found addObject:[NSString stringWithFormat:@"%dp%@", q, fps > 30 ? [NSString stringWithFormat:@"%d", fps] : @""]];
            if ([have containsObject:key]) continue;
            if (best[key]) { // two of one quality: the frame rate the setting asks for, then the better one
                BOOL oldOK = ([best[key][@"fps"] intValue] > 30) == TRWants60(), newOK = (fps > 30) == TRWants60();
                if (oldOK && !newOK) continue;
                if (oldOK == newOK && [best[key][@"bw"] intValue] >= bw) continue;
            }
            NSString *avc = nil;
            for (NSString *c in [codecs componentsSeparatedByString:@","]) { NSString *t = [c stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]; if ([t hasPrefix:@"avc1"]) avc = t; }
            NSString *absURI = [[NSURL URLWithString:uri relativeToURL:base] absoluteString] ?: uri;
            best[key] = @{ @"bw": @(bw), @"inf": inf, @"uri": absURI, @"w": @(w), @"h": @(h), @"q": @(q), @"fps": @(fps > 0 ? fps : 30), @"avc": avc ?: @"avc1.4d401f", @"audio": attr(@"AUDIO") ?: @"" };
        }
        NSMutableArray *added = [NSMutableArray array];
        for (NSNumber *key in best) {
            NSDictionary *b = best[key];
            NSMutableString *pl = [NSMutableString stringWithString:@"#EXTM3U\n#EXT-X-VERSION:4\n#EXT-X-INDEPENDENT-SEGMENTS\n"];
            for (NSString *m in media) if (![b[@"audio"] length] || [m rangeOfString:[NSString stringWithFormat:@"GROUP-ID=\"%@\"", b[@"audio"]]].location != NSNotFound) [pl appendFormat:@"%@\n", m];
            [pl appendFormat:@"%@\n%@\n", b[@"inf"], b[@"uri"]];
            NSString *local = TRServeText(@"m3u8", @"application/vnd.apple.mpegurl", pl);
            if (!local) continue;
            NSDictionary *v = @{ @"width": b[@"w"], @"height": b[@"h"], @"fps": b[@"fps"], @"bitrate": b[@"bw"],
                                 @"mimeType": [NSString stringWithFormat:@"video/mp4; codecs=\"%@\"", b[@"avc"]] };
            NSMutableDictionary *e = [NSMutableDictionary dictionaryWithDictionary:TRMuxedEntry(v, nil, local, 0)];
            e[@"qualityHeight"] = b[@"q"];
            [out addObject:e];
            [have addObject:key];
            [added addObject:e[@"qualityLabel"]];
        }
        NSLog(@"[TubeReplacer] HD HLS list: %@ in H.264; added %@", [found componentsJoinedByString:@" "], [added count] ? [added componentsJoinedByString:@", "] : @"nothing");
    } @catch (NSException *e) { NSLog(@"[TubeReplacer] HD HLS list: %@", e); }
    return out;
}
static BOOL gTRHave360 = NO; // the player answer has YouTube's own muxed 360p
// given: an answer that already has the adaptive streams (the app's own, see TRHDFromPrimary); nil = ask visionOS
static NSArray *TRVisionOSHDFrom(NSString *videoID, NSDictionary *given) {
    @try {
        NSDictionary *j = given;
        for (int attempt = 0; !given && attempt < 2; attempt++) {
            NSDictionary *had = nil;
            BOOL recalled = TRTXRecall(videoID, 101, &had);
            j = TRTXPlayer(videoID, 101);
            if ([[TRJSONUtils stringFromJSON:j keyPath:@"playabilityStatus.status"] isEqualToString:@"OK"]) break;
            // a refusal already known, or every client refused as a bot lately: asking again only adds waiting
            if (recalled || TRTXBotMode() || attempt == 1) break;
            // YouTube turns some requests down at random (UNPLAYABLE): a fresh visitor id, another device and another try
            @synchronized ([TRJSONUtils class]) { [gTRTXVisitor release]; gTRTXVisitor = nil; }
            TRTXPickDevice();
            [NSThread sleepForTimeInterval:0.4];
        }
        if (![j isKindOfClass:[NSDictionary class]]) { NSLog(@"[TubeReplacer] HD visionOS: no player answer for %@", videoID); return nil; }
        NSString *st = [TRJSONUtils stringFromJSON:j keyPath:@"playabilityStatus.status"];
        NSUInteger na = [TRJSONUtils arrayFromJSON:j keyPath:@"streamingData.adaptiveFormats"] ? [[TRJSONUtils arrayFromJSON:j keyPath:@"streamingData.adaptiveFormats"] count] : 0;
        NSLog(@"[TubeReplacer] HD visionOS: %@ status %@, %lu adaptive format(s)", videoID, st, (unsigned long)na);
        if (![st isEqualToString:@"OK"] || !na) return nil;
        id one = [TRPlayerPrefs() objectForKey:@"HDSingleFile"];
        // 10.x lists these as plain muxed streams and plays them as one progressive file: a playlist URL there never loads
        // (0:00 / 0:00, scrubbing jumps back to the start), so 10.x gets the locally merged MP4 instead
        if (TRAppHasHLS() && !(one && [one boolValue]) && majorVersion() != 10) {
            // TubeX's local stream server: the playlist is ready after two small range requests per stream, each fragment
            // is converted to MPEG-TS when the player asks for it (playback starts at once and buffers while playing)
            NSArray *vs = TRAdaptiveVideo(j), *as = TRAdaptiveAudio(j);
            NSMutableArray *pick = [NSMutableArray array]; NSMutableSet *hs = [NSMutableSet set];
            // every quality from 1080p down to 144p (360p is the app's own muxed stream already)
            // (by quality name, not height: wide-screen and vertical videos have other heights; 360p too when YouTube gave
            // no muxed 360p of its own, which is most videos now)
            BOOL own360 = gTRHave360;
            for (NSDictionary *f in vs) {
                int q = TRQualityOf(f);
                NSNumber *key = @(q * 10); // one stream per quality: the frame rate the setting asks for when there are two
                if (q < 144 || (q == 360 && own360) || [hs containsObject:key]) continue;
                if (q != 144 && q != 240 && q != 360 && q != 480 && q != 720 && q != 1080) continue;
                [hs addObject:key]; [pick addObject:f];
            }
            if ([pick count] && [as count]) {
                NSString *why = nil;
                NSTimeInterval t0 = [NSDate timeIntervalSinceReferenceDate];
                NSArray *okIdx = nil;
                NSString *master = TRHLSRemuxCreate(pick, as[0], TRTXUserAgent(101), &okIdx, &why);
                NSLog(@"[TubeReplacer] HD visionOS: local stream %@ in %.1fs (%@)", master ? @"ready" : @"failed", [NSDate timeIntervalSinceReferenceDate] - t0, master ?: why);
                if (master) {
                    // one entry per quality, each a playlist of that quality alone: the quality menu lists them and the player
                    // stays on the picked one (with the whole set it dropped to a lower one while the first pieces were converted)
                    NSMutableArray *out = [NSMutableArray array];
                    NSString *base = [master substringToIndex:[master rangeOfString:@"/" options:NSBackwardsSearch].location]; // (stringByDeletingLastPathComponent turns http:// into http:/)
                    NSMutableArray *lst = [NSMutableArray array];
                    for (NSUInteger n = 0; n < [okIdx count]; n++) {
                        NSDictionary *pf = pick[[okIdx[n] unsignedIntegerValue]];
                        [out addObject:TRMuxedEntry(pf, as[0], [NSString stringWithFormat:@"%@/v%lu.m3u8", base, (unsigned long)n], 0)];
                        [lst addObject:[NSString stringWithFormat:@"v%lu=%dp%@ (%@x%@) itag %@", (unsigned long)n, TRQualityOf(pf), TRFpsOf(pf) > 30 ? [NSString stringWithFormat:@"%d", TRFpsOf(pf)] : @"", pf[@"width"], pf[@"height"], pf[@"itag"]]];
                    }
                    NSLog(@"[TubeReplacer] HD visionOS: qualities %@", [lst componentsJoinedByString:@", "]);
                    { // sizes YouTube has only in codecs these devices cannot play (VP9 / AV1), to tell "not offered" from "lost"
                        NSMutableOrderedSet *other = [NSMutableOrderedSet orderedSet];
                        for (NSDictionary *f in [TRJSONUtils arrayFromJSON:j keyPath:@"streamingData.adaptiveFormats"] ?: @[]) {
                            NSString *mt = [f isKindOfClass:[NSDictionary class]] ? f[@"mimeType"] : nil;
                            if (![mt hasPrefix:@"video/"] || [mt rangeOfString:@"avc1"].location != NSNotFound) continue;
                            NSString *codec = [mt rangeOfString:@"av01"].location != NSNotFound ? @"AV1" : ([mt rangeOfString:@"vp9"].location != NSNotFound || [mt rangeOfString:@"vp09"].location != NSNotFound ? @"VP9" : @"other");
                            [other addObject:[NSString stringWithFormat:@"%dp %@", TRQualityOf(f), codec]];
                        }
                        if ([other count]) NSLog(@"[TubeReplacer] HD visionOS: not playable here (not H.264): %@", [[other array] componentsJoinedByString:@", "]);
                    }
                    // YouTube keeps only some sizes as H.264 separate streams for many videos (the rest are VP9 / AV1, which
                    // these devices cannot play), but its HLS list for Apple devices has every size in H.264: the sizes the
                    // separate streams lack come from there, each as a one-quality playlist served here
                    if (own360) [hs addObject:@3600]; // the app's own 360p is in the list already
                    NSArray *extra = TRHLSExtraQualities(j, hs);
                    if ([extra count]) [out addObjectsFromArray:extra];
                    for (NSDictionary *e in extra) { int q = [e[@"qualityHeight"] intValue]; if (q > 0) [hs addObject:@(q * 10)]; }
                    // 1080p when none of these has it in H.264: the TV and iOS answers often do (as its own stream), else the iOS HLS list
                    if (TRMaxHeight() >= 1080 && ![hs containsObject:@10800]) {
                        NSArray *hd = nil;
                        for (NSNumber *cn in @[@7, @5]) {
                            int c = [cn intValue];
                            NSDictionary *cj = TRTXPlayer(videoID, c);
                            if (![[TRJSONUtils stringFromJSON:cj keyPath:@"playabilityStatus.status"] isEqualToString:@"OK"]) { NSLog(@"[TubeReplacer] HD 1080p: client %d not playable", c); continue; }
                            if (c == 7) cj = TRDecipherStreams(cj);
                            NSDictionary *f1080 = nil;
                            for (NSDictionary *f in TRAdaptiveVideo(cj)) if (TRQualityOf(f) == 1080) { f1080 = f; break; }
                            NSArray *cas = TRAdaptiveAudio(cj);
                            if (!f1080 || ![cas count]) { NSLog(@"[TubeReplacer] HD 1080p: client %d has no H.264 1080p", c); continue; }
                            NSArray *ok1 = nil; NSString *why1 = nil;
                            NSString *m1 = TRHLSRemuxCreate(@[f1080], cas[0], TRTXUserAgent(c), &ok1, &why1);
                            NSLog(@"[TubeReplacer] HD 1080p: client %d itag %@ %@x%@ -> %@", c, f1080[@"itag"], f1080[@"width"], f1080[@"height"], m1 ?: why1);
                            if (m1 && [ok1 count]) {
                                NSString *b1 = [m1 substringToIndex:[m1 rangeOfString:@"/" options:NSBackwardsSearch].location];
                                hd = @[ TRMuxedEntry(f1080, cas[0], [b1 stringByAppendingString:@"/v0.m3u8"], 0) ];
                                break;
                            }
                        }
                        if (!hd) {
                            NSDictionary *ij = TRTXPlayer(videoID, 5);
                            NSMutableArray *got = [NSMutableArray array];
                            for (NSDictionary *e in (ij ? TRHLSExtraQualities(ij, [NSMutableSet setWithSet:hs]) : @[])) if ([e[@"qualityHeight"] intValue] == 1080) [got addObject:e];
                            NSLog(@"[TubeReplacer] HD 1080p: iOS HLS list %@", [got count] ? @"has it" : @"has none either");
                            hd = got;
                        }
                        if ([hd count]) [out addObjectsFromArray:hd];
                    }
                    [out sortUsingComparator:^NSComparisonResult(NSDictionary *x, NSDictionary *y) {
                        int qx = [x[@"qualityHeight"] intValue] ?: [x[@"height"] intValue], qy = [y[@"qualityHeight"] intValue] ?: [y[@"height"] intValue];
                        if (qx != qy) return qx > qy ? NSOrderedAscending : NSOrderedDescending;
                        return [x[@"trFps"] intValue] <= [y[@"trFps"] intValue] ? NSOrderedAscending : NSOrderedDescending;
                    }];
                    return out;
                }
            }
        }
        return TRMuxedHDEx(videoID, j, TRTXUserAgent(101), NO);
    } @catch (NSException *e) { NSLog(@"[TubeReplacer] HD visionOS: %@", e); }
    return nil;
}
static NSArray *TRVisionOSHD(NSString *videoID) { return TRVisionOSHDFrom(videoID, nil); }
// HD from the app's own answer (the creator app's has H.264 up to 1080p): its streams joined locally, as visionOS's are
static NSArray *TRHDFromPrimary(NSString *videoID, NSDictionary *primary) {
    if (![[TRJSONUtils stringFromJSON:primary keyPath:@"playabilityStatus.status"] isEqualToString:@"OK"]) return nil;
    BOOL above = NO;
    for (NSDictionary *f in TRAdaptiveVideo(primary)) if (TRQualityOf(f) > 360) { above = YES; break; }
    NSLog(@"[TubeReplacer] HD: %@ from the app's own answer: %@", videoID, above ? @"has H.264 above 360p" : @"nothing above 360p");
    return above ? TRVisionOSHDFrom(videoID, primary) : nil;
}
static void TRFetchHD(NSString *videoID, NSDictionary *primary, void (^done)(NSDictionary *hd)) {
    { BOOL has = NO; for (NSDictionary *f in TRMuxedFormats(primary)) if ([f[@"height"] intValue] == 360 || [[f[@"itag"] description] isEqualToString:@"18"]) has = YES; gTRHave360 = has; }
    // a minute or longer: the android HD links are refused after the first minute without a PO token, so only the
    // visionOS route is tried; when that gives nothing, 360p
    id len = [primary[@"videoDetails"] isKindOfClass:[NSDictionary class]] ? primary[@"videoDetails"][@"lengthSeconds"] : nil;
    if ([len respondsToSelector:@selector(integerValue)] && [len integerValue] < 60 && TRAppHasHLS()) {
        // short videos (and Shorts): the same local stream first; the older ways only when it gives nothing
        [TRPlayerQueue() addOperationWithBlock:^{
            BOOL producer = [[TRPlayerPrefs() objectForKey:@"StreamType"] isEqualToString:@"producer"];
            NSArray *m = producer ? TRHDFromPrimary(videoID, primary) : nil;
            if (![m count]) m = TRVisionOSHD(videoID);
            if (![m count] && !producer) m = TRHDFromPrimary(videoID, primary);
            if ([m count]) { NSLog(@"[TubeReplacer] HD: %@ (%lds) through the local stream", videoID, (long)[len integerValue]); done(@{ @"muxedFormats": m }); return; }
            NSArray *mm = primary ? TRMuxedHD(videoID, primary) : nil;
            if ([mm count]) { done(@{ @"muxedFormats": mm }); return; }
            TRFetchHDFallback(videoID, primary, done);
        }];
        return;
    }
    if ([len respondsToSelector:@selector(integerValue)] && [len integerValue] >= 60) {
        [TRPlayerQueue() addOperationWithBlock:^{
            BOOL producer = [[TRPlayerPrefs() objectForKey:@"StreamType"] isEqualToString:@"producer"];
            NSArray *m = producer ? TRHDFromPrimary(videoID, primary) : nil;
            if (![m count]) m = TRVisionOSHD(videoID);
            if (![m count] && !producer) m = TRHDFromPrimary(videoID, primary);
            if ([m count]) { NSLog(@"[TubeReplacer] HD: %@ (%lds) in HD through visionOS", videoID, (long)[len integerValue]); done(@{ @"muxedFormats": m }); return; }
            // TubeX's next source: the iOS client's own HLS stream list (+fetchMaster:client:)
            if (TRAppHasHLS()) {
                NSDictionary *ij = TRTXPlayer(videoID, 5);
                NSString *hls = [TRJSONUtils stringFromJSON:ij keyPath:@"streamingData.hlsManifestUrl"];
                if ([hls length]) {
                    NSInteger code = 0;
                    NSData *md = TRSyncGET(hls, TRTXUserAgent(5), nil, &code);
                    NSString *ms = md ? [[[NSString alloc] initWithData:md encoding:NSUTF8StringEncoding] autorelease] : nil;
                    NSLog(@"[TubeReplacer] HD: iOS HLS master http=%ld (%lu bytes)", (long)code, (unsigned long)[md length]);
                    if (code == 200 && [ms hasPrefix:@"#EXTM3U"]) { done(@{ @"streamingData": @{ @"hlsManifestUrl": hls } }); return; }
                }
                NSString *web = TRWebHLSForVideo(videoID);
                if (web) { done(@{ @"streamingData": @{ @"hlsManifestUrl": web } }); return; }
            }
            NSLog(@"[TubeReplacer] HD: %@ is %lds long and visionOS gave no HD, playing 360p", videoID, (long)[len integerValue]);
            done(nil);
        }];
        return;
    }
    if (primary) {
        [TRPlayerQueue() addOperationWithBlock:^{
            NSArray *m = TRMuxedHD(videoID, primary);
            if ([m count]) { done(@{ @"muxedFormats": m }); return; }
            // the android links stop after about a minute: fetch the whole video through the web player's SABR instead (up to 20 min)
            NSDictionary *se = TRSabrMuxEntry(videoID, primary);
            if (se) { done(@{ @"muxedFormats": @[se] }); return; }
            TRFetchHDFallback(videoID, primary, done);
        }];
        return;
    }
    TRFetchHDFallback(videoID, primary, done);
}
static void TRFetchHDFallback(NSString *videoID, NSDictionary *primary, void (^done)(NSDictionary *hd)) {
    if (TRAppHasHLS()) {
        // HLS first: its segments carry audio and video together (the separate adaptive streams played garbled or not at all)
        [TRPlayerQueue() addOperationWithBlock:^{
            NSString *hls = TRWebHLSForVideo(videoID);
            if (hls) { done(@{ @"streamingData": @{ @"hlsManifestUrl": hls } }); return; }
            NSLog(@"[TubeReplacer] HD: no web HLS for %@, keeping 360p", videoID);
            done(nil);
        }];
        return;
    }
    NSArray *clients = @[[YoutubeClientType androidVrClient], [YoutubeClientType visionOSClient],
                         [YoutubeClientType tvEmbeddedClient], [YoutubeClientType iosClient]];
    TRTryHDClient(videoID, clients, 0, primary, nil, done);
}

static void TRTryHDClient(NSString *videoID, NSArray *clients, NSUInteger index, NSDictionary *candidate, NSString *ua, void (^done)(NSDictionary *hd)) {
    void (^next)(void) = ^{
        if (index >= [clients count]) {
            if (!TRAppHasHLS()) { NSLog(@"[TubeReplacer] HD: no usable HD stream for %@", videoID); done(nil); return; }
            [TRPlayerQueue() addOperationWithBlock:^{
                NSString *hls = TRWebHLSForVideo(videoID);
                done(hls ? @{ @"streamingData": @{ @"hlsManifestUrl": hls } } : nil);
            }];
            return;
        }
        YoutubeClientType *client = clients[index];
        [NSURLConnection sendAsynchronousRequest:TRPlayerRequest(videoID, client) queue:TRPlayerQueue()
                               completionHandler:^(NSURLResponse *resp, NSData *data, NSError *err) {
            id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            NSDictionary *json = [parsed isKindOfClass:[NSDictionary class]] ? parsed : nil;
            NSString *st = [TRJSONUtils stringFromJSON:json keyPath:@"playabilityStatus.status"];
            if (![st isEqualToString:@"OK"]) {
                NSLog(@"[TubeReplacer] HD: client %lu not playable for %@ (%@)", (unsigned long)index, videoID,
                      [TRJSONUtils stringFromJSON:json keyPath:@"playabilityStatus.reason"] ?: st ?: [err localizedDescription]);
                TRTryHDClient(videoID, clients, index + 1, nil, nil, done);
                return;
            }
            TRTryHDClient(videoID, clients, index, json, client.useragent ?: @"", done);
        }];
    };
    // candidate == nil: fetch from this client; otherwise verify it
    if (!candidate) { next(); return; }
    NSArray *v = TRAdaptiveVideo(candidate), *a = TRAdaptiveAudio(candidate);
    BOOL fromPrimary = (ua == nil);
    void (^fail)(NSString *) = ^(NSString *why) {
        NSLog(@"[TubeReplacer] HD: %@ (%@) for %@", why, fromPrimary ? @"primary" : [NSString stringWithFormat:@"client %lu", (unsigned long)index], videoID);
        TRTryHDClient(videoID, clients, fromPrimary ? 0 : index + 1, nil, nil, done);
    };
    if (![v count] || ![a count] || [v[0][@"height"] intValue] <= 360) { fail(@"no HD adaptive streams"); return; }
    TRProbeStream(v[0][@"url"], ua, ^(BOOL vok) {
        if (!vok) { fail(@"video stream refused"); return; }
        TRProbeStream(a[0][@"url"], ua, ^(BOOL aok) {
            if (!aok) { fail(@"audio stream refused"); return; }
            NSLog(@"[TubeReplacer] HD: %lux%@ ok for %@", (unsigned long)[v count], v[0][@"height"], videoID);
            done(candidate);
        });
    });
}

// For innertube.x (apps that parse the player JSON themselves): the HD streams as JSON dictionaries, or nil.
BOOL TRHDOnlyMode(void) { return TRHDOnly(); }
void TRFetchHDFormatsJSON(NSString *videoID, NSDictionary *primary, void (^done)(NSArray *adaptive, NSString *hls)) {
    if (!TRHDEnabled()) { done(nil, nil); return; }
    TRFetchHD(videoID, primary, ^(NSDictionary *hd) {
        if (!hd) { done(nil, nil); return; }
        if (hd[@"muxedFormats"]) {
            NSMutableArray *ms = [NSMutableArray array];
            for (NSDictionary *f in hd[@"muxedFormats"]) { NSMutableDictionary *m = [NSMutableDictionary dictionaryWithDictionary:f]; m[@"muxed"] = @YES; [ms addObject:m]; }
            done(ms, nil); return;
        }
        // the HLS list with the original audio only (the apps play the first rendition, often a dubbed one)
        if (TRHLSURL(hd)) { done(nil, TROriginalAudioHLS(TRHLSURL(hd), TRTXUserAgent(5))); return; }
        NSMutableArray *out = [NSMutableArray array];
        NSMutableSet *heights = [NSMutableSet set];
        NSArray *all = [[TRAdaptiveVideo(hd) arrayByAddingObjectsFromArray:TRAdaptiveAudio(hd)] copy];
        for (NSDictionary *f in all) {
            BOOL isVideo = [f[@"mimeType"] hasPrefix:@"video/"];
            if (isVideo) { if ([heights containsObject:@(TRQualityOf(f))]) continue; [heights addObject:@(TRQualityOf(f))]; }
            NSMutableDictionary *m = [NSMutableDictionary dictionaryWithDictionary:f];
            for (NSString *k in @[@"initRange", @"indexRange"]) {
                NSDictionary *r = f[k];
                m[k] = @{ @"start": @([r[@"start"] longLongValue]), @"end": @([r[@"end"] longLongValue]) };
            }
            m[@"quality"] = isVideo ? TRQualityName([f[@"height"] intValue]) : @"medium";
            [out addObject:m];
        }
        [all release];
        if ([out count] > 1) { done(out, nil); return; }
        NSString *hls = [TRJSONUtils stringFromJSON:hd keyPath:@"streamingData.hlsManifestUrl"];
        done(nil, [hls length] ? TROriginalAudioHLS(hls, TRTXUserAgent(5)) : nil);
    });
}

NSArray *TRTXCaptionTracks(NSString *videoID);
static id TRMakePlayerResponse(NSString *videoID, NSDictionary *json, NSURL *overrideStream, NSDictionary *hdJSON) {
    id response = TRPBBuilder(@"YTIPlayerResponse");
    if (!response) return nil;

    // playability: status 0 == OK (YTIPlayabilityStatus -isPlayable is status == 0)
    id status = TRPBBuilder(@"YTIPlayabilityStatus");
    TRPBSetInt(status, @"status", 0);
    TRPBSetObject(response, @"playabilityStatus", TRPBBuild(status));

    // video details
    id details = TRPBBuilder(@"YTIVideoDetails");
    TRPBSetObject(details, @"videoId", videoID);
    NSString *title = [TRJSONUtils stringFromJSON:json keyPath:@"videoDetails.title"];
    TRPBSetObject(details, @"title", title ?: @"");
    NSDictionary *vd = [json[@"videoDetails"] isKindOfClass:[NSDictionary class]] ? json[@"videoDetails"] : nil;
    TRPBSetUInt64(details, @"lengthSeconds", (unsigned long long)[vd[@"lengthSeconds"] longLongValue]);
    TRPBSetBool(details, @"isLive", [vd[@"isLive"] boolValue]);
    TRPBSetObject(response, @"videoDetails", TRPBBuild(details));

    // streaming data
    id streaming = TRPBBuilder(@"YTIStreamingData");
    NSMutableArray *formats = [NSMutableArray array];
    if (overrideStream) {
        id f = TRMakeFormatStream([overrideStream absoluteString],
                                  @"video/mp4; codecs=\"avc1.42001E, mp4a.40.2\"", 18, 0, 640, 360, 0, @"medium");
        if (f) [formats addObject:f];
    } else {
        for (NSDictionary *f in TRMuxedFormats(json)) {
            id fs = TRMakeFormatStream(f[@"url"], f[@"mimeType"], [f[@"itag"] intValue], [f[@"bitrate"] intValue],
                                       [f[@"width"] intValue], [f[@"height"] intValue],
                                       [f[@"contentLength"] longLongValue], f[@"quality"] ?: @"medium");
            if (fs) [formats addObject:fs];
        }
    }
    BOOL muxApplied = NO;
    NSArray *mfs = [hdJSON[@"muxedFormats"] isKindOfClass:[NSArray class]] ? hdJSON[@"muxedFormats"] : nil;
    if ([mfs count]) { // also when YouTube gave no muxed 360p (the bot-check fallback clients): the HD stream is then the only one
        NSUInteger at = 0;
        for (NSDictionary *mf in mfs) {
            id fs = TRMakeFormatStreamFL(mf[@"url"], mf[@"mimeType"], [mf[@"itag"] intValue], [mf[@"bitrate"] intValue], [mf[@"width"] intValue],
                                         [mf[@"height"] intValue], [mf[@"contentLength"] longLongValue], mf[@"quality"], [mf[@"trFps"] intValue], mf[@"qualityLabel"]);
            if (fs) { [formats insertObject:fs atIndex:at++]; muxApplied = YES; }
        }
    }
    BOOL hdApplied = NO; // the apps take the muxed 360p stream whenever it is listed, so HD replaces it
    if (![formats count]) TRPBSetObject(streaming, @"hlsManifestUrl", TRHLSURL(json));
    NSString *hdHLS = hdJSON ? TRHLSURL(hdJSON) : nil;
    BOOL hlsApplied = NO;
    if (hdHLS && [formats count]) { TRPBSetObject(streaming, @"hlsManifestUrl", hdHLS); hdApplied = YES; hlsApplied = YES; }
    if (hdJSON && !hdHLS && [formats count]) {
        // HD: separate H.264 video + AAC audio, merged by the app (MLMergedStreamHTTPResponse); the muxed 360p stays as the fallback
        NSMutableArray *adaptive = [NSMutableArray array];
        NSMutableSet *heights = [NSMutableSet set];
        for (NSDictionary *f in TRAdaptiveVideo(hdJSON)) {
            if ([heights containsObject:@(TRQualityOf(f))]) continue;
            [heights addObject:@(TRQualityOf(f))];
            int h = [f[@"height"] intValue];
            id fs = TRMakeFormatStreamEx(f[@"url"], f[@"mimeType"], [f[@"itag"] intValue], [f[@"bitrate"] intValue],
                                         [f[@"width"] intValue], h, [f[@"contentLength"] longLongValue], TRQualityName(TRQualityOf(f)),
                                         f[@"initRange"], f[@"indexRange"]);
            if (fs) [adaptive addObject:fs];
        }
        for (NSDictionary *f in TRAdaptiveAudio(hdJSON)) {
            id fs = TRMakeFormatStreamEx(f[@"url"], f[@"mimeType"], [f[@"itag"] intValue], [f[@"bitrate"] intValue],
                                         0, 0, [f[@"contentLength"] longLongValue], @"medium", f[@"initRange"], f[@"indexRange"]);
            if (fs) [adaptive addObject:fs];
        }
        id aarr = [adaptive count] > 1 ? TRPBObjectArray(adaptive) : nil;
        if (aarr) { TRPBSetObject(streaming, @"adaptiveFormatsArray", aarr); hdApplied = YES; }
    }
    if (muxApplied) hdApplied = YES;
    if (!(hdApplied && !muxApplied && (hlsApplied || TRHDOnly()))) { id arr = TRPBObjectArray(formats); if (arr) TRPBSetObject(streaming, @"formatsArray", arr); }
    NSLog(@"[TubeReplacer] player response for %@: %@", videoID, hdApplied ? (TRHDOnly() ? @"HD only" : @"HD + 360p muxed") : @"360p muxed");
    TRPBSetObject(response, @"streamingData", TRPBBuild(streaming));

    // captions: remember the tracks (captions.x answers the app's track-list request from
    // this) and advertise captions so the subtitles button appears.
    NSArray *captionTracks = [TRJSONUtils arrayFromJSON:json keyPath:@"captions.playerCaptionsTracklistRenderer.captionTracks"];
    if (![captionTracks count] && ![NSThread isMainThread]) captionTracks = TRTXCaptionTracks(videoID); // bot-check answers have none
    TRCacheCaptionTracks(videoID, captionTracks);
    if (TRHasCaptionTracks(videoID)) {
        id renderer = TRPBBuilder(@"YTIPlayerCaptionsRenderer");
        TRPBSetObject(renderer, @"baseUrl", TRCaptionBaseURL(videoID));
        id supported = TRPBBuilder(@"YTICaptionsSupportedRenderers");
        TRPBSetObject(supported, @"playerCaptionsRenderer", TRPBBuild(renderer));
        TRPBSetObject(response, @"captions", TRPBBuild(supported));
    }

    return TRPBBuild(response);
}

#pragma mark - Hook

%hook YTPlayerService

- (void)makePlayerRequestWithVideoID:(NSString *)videoID responseBlock:(id)responseBlock errorBlock:(id)errorBlock {
    if (![videoID length]) { %orig; return; }

    NSDictionary *prefs = TRPlayerPrefs();
    NSString *type = prefs[@"StreamType"];
    NSURL *override = nil;
    if ([type isEqualToString:@"tuberepair"]) {
        override = [NSURL URLWithString:[@"https://tuberepair.uptimetrackers.com/getvideo/" stringByAppendingString:videoID]];
    } else if ([type isEqualToString:@"custom"] && [prefs[@"CustomStreamURL"] length]) {
        override = [NSURL URLWithString:[prefs[@"CustomStreamURL"] stringByReplacingOccurrencesOfString:@"%v" withString:videoID]];
    }

    id responseCopy = [responseBlock copy];
    id errorCopy = [errorBlock copy];
    id service = [self retain];

    void (^deliver)(NSDictionary *, NSString *, NSDictionary *) = ^(NSDictionary *json, NSString *failure, NSDictionary *hd) {
        @try {
            if (!json && !override) {
                NSError *error = [NSError errorWithDomain:@"TubeReplacer" code:100
                                                 userInfo:@{NSLocalizedDescriptionKey: failure ?: @"Unable to load this video."}];
                TRDeliverError(service, errorCopy, error);
            } else {
                id response = TRMakePlayerResponse(videoID, json, override, hd);
                if (response) {
                    TRDeliverResponse(service, responseCopy, response);
                } else {
                    NSError *error = [NSError errorWithDomain:@"TubeReplacer" code:101
                                                     userInfo:@{NSLocalizedDescriptionKey: @"Unable to build the player response."}];
                    TRDeliverError(service, errorCopy, error);
                }
            }
        } @catch (NSException *e) {
            NSLog(@"[TubeReplacer] failed to deliver player response: %@", e);
            NSError *error = [NSError errorWithDomain:@"TubeReplacer" code:102
                                             userInfo:@{NSLocalizedDescriptionKey: [e reason] ?: @"Playback error."}];
            TRDeliverError(service, errorCopy, error);
        }
        [responseCopy release];
        [errorCopy release];
        [service release];
    };
    TRPlayerFetchDone done = ^(NSDictionary *json, NSString *failure) {
        if (json && !override && TRHDEnabled()) {
            TRFetchHD(videoID, json, ^(NSDictionary *hd) { deliver(json, failure, hd); });
        } else deliver(json, failure, nil);
    };

    if (override) {
        // The stream URL is already known; still try to fetch metadata (length) but don't depend on it.
        TRFetchPlayer(videoID, TRClientsForPreference(nil), 0, nil, ^(NSDictionary *json, NSString *failure) {
            done(json, failure);
        });
    } else {
        // the same fetch as the video page (more clients, retries, signed-in retry, bot-check fallback): with only the
        // preferred clients every request hit "Sign in to confirm you're not a bot" and 2.2.0 played nothing
        TRFetchPlayerJSON(videoID, done);
    }
}

%end

// the local HD stream (other routes) asks here for a playable answer before its own requests: the iOS, then the visionOS
// player (TRTXPlayer remembers playable answers for it)
__attribute__((constructor)) static void TRPlayerFinderInit(void) {
    TRSetPlayerFinder(^NSDictionary *(NSString *vid) {
        NSDictionary *j = TRTXPlayer(vid, 5);
        if (!TRPlayable(j)) j = TRTXPlayer(vid, 101);
        return TRPlayable(j) ? j : nil;
    });
}
