// getvideo.x
// TubeReplacer
//
// Video detail request and parsing hooks
// Makes both /player (for streams) and /next (for likes) requests

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#include "appheaders.h"
#include "general.h"
#include "common/preferences.h"
#include "Translators/TRTranslators.h"
#import "common/challengesolver/challengesolver-potokens.h"

// Forward declare new methods for YTVideoParser
@interface YTVideoParser : NSObject
-(id)parseElement:(id)fp8 error:(id *)fp12;
// New methods
-(NSDictionary *)fetchNextDataForVideoId:(NSString *)videoId;
-(void)enhanceVideo:(id)video withNextData:(NSDictionary *)nextData;
@end

extern void TRFetchPlayerJSON(NSString *videoID, void (^done)(NSDictionary *json, NSString *failure));
extern NSString *TRFetchFastHLS(NSString *videoID);
extern void TRFetchHDFormatsJSON(NSString *videoID, NSDictionary *primary, void (^done)(NSArray *adaptive, NSString *hls));
#import <objc/message.h>

#pragma mark - Request Dispatch

%hook YTGDataService

-(void)makeVideoRequestWithVideoID:(NSString*)videoId responseBlock:(id)responseBlock errorBlock:(id)errorBlock {
    id videoCache = [self valueForKey:l(@"videoCache")];
    id cachedVideo = [videoCache objectForKey:videoId];
   
   

    if (cachedVideo) {
        [self performResponseBlock:responseBlock response:cachedVideo];
    } else {
        // The same multi-client fetch the newer versions use (android VR / iOS / android, retried when YouTube
        // refuses at random, signed-in retry for gated videos, links served through the local proxy).
        // A single web/android request here left 2.0.0 and 1.x with "video deleted" whenever that one client failed.
        id parser = [self valueForKey:l(@"videoParser")];
        id responseCopy = [responseBlock copy];
        id errorCopy = [errorBlock copy];
        id service = [self retain];
        [parser retain];
        NSString *vid = [videoId copy];
        TRFetchPlayerJSON(vid, ^(NSDictionary *json00, NSString *failure) {
          // 1.x - 2.1: YouTube's own HLS list first (playback starts at once); the local HD stream only when there is none
          NSString *fast = (json00 && ![NSThread isMainThread]) ? TRFetchFastHLS(vid) : nil;
          if ([fast length]) {
              NSMutableDictionary *fj = [NSMutableDictionary dictionaryWithDictionary:json00];
              NSMutableDictionary *fsd = [NSMutableDictionary dictionaryWithDictionary:[json00[@"streamingData"] isKindOfClass:[NSDictionary class]] ? json00[@"streamingData"] : @{}];
              fsd[@"hlsManifestUrl"] = fast;
              fj[@"streamingData"] = fsd;
              fj[@"__trSkipHD"] = @YES;
              json00 = fj;
          }
          NSDictionary *json0 = json00;
          void (^hdStep)(NSDictionary *, void (^)(NSArray *, NSString *)) = ^(NSDictionary *pj, void (^cb)(NSArray *, NSString *)) {
              if ([pj[@"__trSkipHD"] boolValue]) cb(nil, nil); else TRFetchHDFormatsJSON(vid, pj, cb);
          };
          // HD (1.x / 2.0.0): these apps play one URL, so the HD stream goes in as an HLS stream (format 4, which the
          // stream picker prefers over the 360p one): the HD fetch's HLS link, or its best single-quality local stream
          hdStep(json0, ^(NSArray *adaptive, NSString *hls) {
           dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            NSDictionary *json = json0;
            NSString *hdURL = hls;
            int hdHeight = 0;
            if (![hdURL length]) {
                for (NSDictionary *f in adaptive) {
                    if (![f[@"muxed"] boolValue] || ![f[@"url"] length]) continue;
                    int h = [f[@"height"] intValue];
                    if (h > hdHeight) { hdHeight = h; hdURL = f[@"url"]; }
                }
            }
            // a path-joined local link comes out as "http:/127.0.0.1:..." (one slash): AVPlayer and NSURL need both

            if ([hdURL hasPrefix:@"http:/"] && ![hdURL hasPrefix:@"http://"]) hdURL = [@"http://" stringByAppendingString:[hdURL substringFromIndex:6]];
            if ([hdURL length] && json0) {
                NSMutableDictionary *mj0 = [NSMutableDictionary dictionaryWithDictionary:json0];
                NSMutableDictionary *sd = [NSMutableDictionary dictionaryWithDictionary:[json0[@"streamingData"] isKindOfClass:[NSDictionary class]] ? json0[@"streamingData"] : @{}];
                sd[@"hlsManifestUrl"] = hdURL;
                mj0[@"streamingData"] = sd;
                json = mj0;
            }
            if ([json0[@"__trSkipHD"] boolValue]) NSLog(@"[TubeReplacer] video %@: HD through YouTube's HLS list", vid);
            else NSLog(@"[TubeReplacer] video %@: HD %@", vid, [hdURL length] ? [NSString stringWithFormat:@"%@ (%@)", hdHeight ? [NSString stringWithFormat:@"%dp", hdHeight] : @"HLS", hdURL] : @"not available (360p)");
            id video = nil;
            if (json) {
                NSMutableDictionary *mj = [NSMutableDictionary dictionaryWithDictionary:json];
                mj[@"__trPlainURLs"] = @YES;
                @try { video = [parser parseElement:mj error:nil]; }
                @catch (NSException *e) { NSLog(@"[TubeReplacer] video %@: parse threw %@", vid, e); }
            }
            NSLog(@"[TubeReplacer] video %@: %@", vid, video ? @"ok" : (failure ?: @"no video"));
            dispatch_async(dispatch_get_main_queue(), ^{
                @try {
                    if (video) {
                        @try { [[service valueForKey:l(@"videoCache")] setObject:video forKey:vid]; } @catch (NSException *e) {}
                        ((void (*)(id, SEL, id, id))objc_msgSend)(service, NSSelectorFromString(@"performResponseBlock:response:"), responseCopy, video);
                    } else {
                        NSError *err = [NSError errorWithDomain:@"TubeReplacer" code:100 userInfo:@{ NSLocalizedDescriptionKey: failure ?: @"Unable to load this video." }];
                        ((void (*)(id, SEL, id, id))objc_msgSend)(service, NSSelectorFromString(@"performErrorBlock:error:"), errorCopy, err);
                    }
                } @catch (NSException *e) { NSLog(@"[TubeReplacer] video %@: delivery threw %@\n%@", vid, e, [e callStackSymbols]); }
                [responseCopy release]; [errorCopy release]; [service release]; [parser release]; [vid release];
            });
           });
          });
        });
    }
}

%end

#pragma mark - Video Parsing

%hook YTVideoParser

-(YTVideo*)parseElement:(id)body error:(NSError*)error {
    if (![body isKindOfClass:[NSDictionary class]]) {
        NSLog(@"YTVideoParser: input is not NSDictionary");
        return nil;
    }
    
    TRVideoTranslator *translator = [[[TRVideoTranslator alloc] init] autorelease];
    NSError *translatorError = nil;
    id video = nil;
    @try {
        video = [translator translateJSON:body error:&translatorError];
    } @catch (NSException *e) {
        NSLog(@"[TubeReplacer] video translator exception: %@ — %@", [e name], [e reason]);
        return nil;
    }
    
    if (translatorError) {
        NSLog(@"TRVideoTranslator error: %@", translatorError);
        return nil;
    }
    
    // Enhance with /next data for like counts
    NSString *videoId = [TRJSONUtils stringFromJSON:body keyPath:@"videoDetails.videoId"];
    
    if (videoId && video) {
        @try {
            NSDictionary *nextData = [self fetchNextDataForVideoId:videoId];
            if (nextData) {
                [translator enhanceVideo:video withNextResponse:nextData];
            }
        } @catch (NSException *e) {
            NSLog(@"Failed to fetch /next data: %@", e);
        }
    }
    
    return video;
}

%new
-(NSDictionary *)fetchNextDataForVideoId:(NSString *)videoId {
    // Synchronous request to /next endpoint
    // Consider making this async for better UX BUT im lazy
    NSDictionary *preferences = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/Preferences/dev.preloading.tubereplacer.preferences.plist"];
    NSMutableDictionary *allData = [NSMutableDictionary dictionary];

    // the player JSON now always comes from the plain (android / iOS) clients, which carry no microformat: the like count and
    // the upload date come from /next whatever the stream setting
    if (YES) {
        NSURL *url = [NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/next?prettyPrint=false"];
    
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
        [request setHTTPMethod:@"POST"];
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        

        [request setHTTPBody:[TRRequestBuilder nextBodyWithVideoId:videoId 
                                                            client:[YoutubeClientType webMobileClient]]];
        // TODO: figure out how to get authentication here
        // [authentication authorizeNSRequest:&request];
        NSURLResponse *response = nil;
        NSError *reqError = nil;
        NSData *data = [NSURLConnection sendSynchronousRequest:request returningResponse:&response error:&reqError];
        
        if (!reqError && data) {
            NSError *jsonError = nil;

            allData[@"next"] = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonError];
        }
    }

    
    // TODO: this should be running at the same time as the next request
    id rawUseRTYDL = preferences[@"UseRTYDL"];
    BOOL useRTYDL = rawUseRTYDL ? [rawUseRTYDL boolValue] : YES; // default YES when unset

    if (!useRTYDL) {
        return allData;
    }
    NSURL *rytdl = [NSURL URLWithString:[NSString stringWithFormat:@"https://returnyoutubedislikeapi.com/votes?videoId=%@", videoId]];
    
    NSMutableURLRequest *requestDL = [NSMutableURLRequest requestWithURL:rytdl];
    [requestDL setHTTPMethod:@"GET"];
    
    NSURLResponse *responseDL = nil;
    NSError *reqErrorDL = nil;
    NSData *dataDL = [NSURLConnection sendSynchronousRequest:requestDL returningResponse:&responseDL error:&reqErrorDL];
    
    if (!reqErrorDL && dataDL) {
        NSError *jsonErrorDL = nil;
        allData[@"dislikes"] = [NSJSONSerialization JSONObjectWithData:dataDL options:0 error:&jsonErrorDL];
    }
    
    return allData;
}

%end

// this is just for debugging setting strings as NSURL
%hook __NSCFString

%new
-(id)host {
    NSLog(@"String got a host call!");
    [%c(GIPToast) showTodo];
    return nil; // things go wrong here
}
%end

BOOL bkgPlayPref(void)
{
    NSDictionary *preferences = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/Preferences/dev.preloading.tubereplacer.preferences.plist"];
    return PreferencesBoolValue(preferences, @"BkgPlay", YES);
}

void setBackgroundPlaybackAllowed(id obj)
{
    // 1.0.0 & 1.0.1 don't have this field and would crash
    // 1.1.0 has this field, but the logic is incomplete
    if ([version() isEqualToString:@"1.0.0"] || [version() isEqualToString:@"1.0.1"])
        return;

    // Only MLPlayer has the ivar in 2.1.0+, under a different name in 2.1.0
    // ("hidden playback"); KVC on a missing key would throw.
    id bkgPlay = bkgPlayPref() ? @YES : @NO;
    if (TRHasIvar(obj, l(@"backgroundPlaybackAllowed")))
        [obj setValue:bkgPlay forKey:l(@"backgroundPlaybackAllowed")];
    else if (TRHasIvar(obj, l(@"hiddenPlaybackAllowed")))
        [obj setValue:bkgPlay forKey:l(@"hiddenPlaybackAllowed")];
}

%hook YTPlayer
-(BOOL)backgroundPlaybackAllowed
{
    return bkgPlayPref();
}
-(void)setStreamURL:(id)streamURL initialMediaTime:(double)initialMediaTime airPlayAllowed:(BOOL)airPlayAllowed {
    %orig;
    setBackgroundPlaybackAllowed(self);
}
%end

%hook YTPlayerController
- (void)appDidEnterBackground
{
    setBackgroundPlaybackAllowed(self);
    %orig;
}

- (void)appDidBecomeActive
{
    setBackgroundPlaybackAllowed(self);
    %orig;
}

- (void)appWillResignActive
{
    setBackgroundPlaybackAllowed(self);
    %orig;
}

-(void)loadVideoStream
{
    %orig;
    setBackgroundPlaybackAllowed(self);
}
%end

%hook YTPlayerViewController
- (void)appWillResignActive
{
    setBackgroundPlaybackAllowed(self);
    %orig;
}
- (void)playerStateDidChangeToPlaying
{
    setBackgroundPlaybackAllowed(self);
    %orig;
}
-(BOOL)backgroundPlaybackAllowed
{
    return bkgPlayPref();
}

%end

%hook MLPlayer

- (void)appDidBecomeActive
{
    setBackgroundPlaybackAllowed(self);
    %orig;
}
- (void)appDidEnterBackground
{
    setBackgroundPlaybackAllowed(self);
    %orig;
}
-(BOOL)backgroundPlaybackAllowed
{
    return bkgPlayPref();
}

%end

// 2.2.0: background playback is decided per player data here, then passed to MLPlayer.
%hook YTPlayerViewController

-(BOOL)backgroundPlaybackAllowedForPlayerData:(id)playerData {
    return bkgPlayPref() ? YES : %orig;
}

// 2.1.0 calls it "hidden playback"
-(BOOL)hiddenPlaybackAllowedForPlayerData:(id)playerData {
    return bkgPlayPref() ? YES : %orig;
}

%end
