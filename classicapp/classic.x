// classic.x
// TubeReplacer - classic (Apple / "Invoxi") YouTube app support
//
// The classic app's UI sits on top of the private YouTube.framework, which fetches
// GData v2 Atom feeds (dead since 2015). Every list of videos in the app comes out
// of a YTSearchRequest (a YTFeedRequest -> YTXMLHTTPRequest -> XMLSAXHTTPRequest).
//
// Instead of emulating Atom XML we let the framework's own machinery run (so
// loading state, spinners, errors and delegate callbacks all behave natively),
// but:
//   1. point the request at an InnerTube endpoint (see -tr_load...),
//   2. replace -[YTFeedRequest parseData:] so the JSON response is turned into
//      YTVideo objects instead of being fed to the XML parser.
//
// Playback URLs are resolved lazily when the player asks for them.

#import <Foundation/Foundation.h>
#import "trlog.h"
#import <objc/runtime.h>
#import <dlfcn.h>
#import <objc/message.h>
#import "appheaders.h"
#import "TRRequestBuilder.h"
#import "TRJSONUtils.h"
#import "common/YoutubeClientType.h"
#import "classicauth.h"
#import "common/SABR/TRMuxer.h"
#import "common/tls/TRTLS.h"

static NSString *const kTRCResolveHost = @"tr-resolve.invalid";
static const char kTRCInfoKey;

#pragma mark - Small helpers

static NSDictionary *TRCPrefs(void) {
    return [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/Preferences/dev.preloading.tubereplacer.preferences.plist"];
}

// A synchronous request through the tweak's own TLS (iPhone OS 3 / iOS 4 cannot reach YouTube with their own: TLS 1.0
// only), else the system's networking
static NSData *TRCSend(NSURLRequest *r, NSHTTPURLResponse **respOut, NSInteger *code, NSError **err) {
    if (code) *code = 0;
    if (respOut) *respOut = nil;
    if (TRTLSAvailable() && [[[[r URL] scheme] lowercaseString] isEqualToString:@"https"]) {
        NSInteger c = 0;
        NSData *d = TRTLSSendRequest(r, &c);
        if (d) { if (code) *code = c; return d; }
    }
    NSHTTPURLResponse *resp = nil;
    NSData *d = [NSURLConnection sendSynchronousRequest:r returningResponse:&resp error:err];
    if (respOut) *respOut = resp;
    if (code) *code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? [resp statusCode] : 0;
    return d;
}

static NSMutableDictionary *TRCTokens(void) {
    static NSMutableDictionary *t = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ t = [[NSMutableDictionary alloc] init]; });
    return t;
}

static NSMutableDictionary *TRCStreamCache(void) {
    static NSMutableDictionary *t = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ t = [[NSMutableDictionary alloc] init]; });
    return t;
}

static NSMutableURLRequest *TRCMakeRequest(NSString *endpoint, NSData *body, YoutubeClientType *client, BOOL noauth) {
    NSString *u = [NSString stringWithFormat:@"https://www.youtube.com/youtubei/v1/%@?key=AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8&prettyPrint=false%@",
                   endpoint, noauth ? @"&noauth=1" : @""];
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:u]
                                                     cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                 timeoutInterval:30.0];
    [r setHTTPMethod:@"POST"];
    [r setHTTPBody:body];
    [r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    if ([client.useragent length]) [r setValue:client.useragent forHTTPHeaderField:@"User-Agent"];
    return r;
}

// "1,234 views" / "1.2M views" / "35K" -> number
static unsigned int TRCParseCount(NSString *s) {
    if (![s length]) return 0;
    NSString *t = [[s lowercaseString] stringByReplacingOccurrencesOfString:@"views" withString:@""];
    t = [t stringByReplacingOccurrencesOfString:@"view" withString:@""];
    t = [t stringByReplacingOccurrencesOfString:@"," withString:@""];
    t = [t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    double mult = 1;
    if ([t hasSuffix:@"k"]) mult = 1e3; else if ([t hasSuffix:@"m"]) mult = 1e6; else if ([t hasSuffix:@"b"]) mult = 1e9;
    if (mult != 1) t = [t substringToIndex:[t length] - 1];
    double v = [t doubleValue] * mult;
    if (v < 0) v = 0;
    if (v > 4294967295.0) v = 4294967295.0;
    return (unsigned int)v;
}

#pragma mark - JSON -> video dictionaries

static NSString *TRCFirstString(NSDictionary *d, NSArray *paths) {
    for (NSString *p in paths) {
        NSString *s = [TRJSONUtils stringFromJSON:d keyPath:p];
        if ([s length]) return s;
    }
    return nil;
}

static NSDictionary *TRCParseItem(NSString *type, NSDictionary *d) {
    if (![d isKindOfClass:[NSDictionary class]]) return nil;
    if (d[@"upcomingEventData"]) return nil; // scheduled / not playable yet

    BOOL lockup = [type isEqualToString:@"lockupViewModel"];
    BOOL tile = [type isEqualToString:@"tileRenderer"];
    BOOL plist = [type isEqualToString:@"playlistVideoRenderer"];
    NSString *vid = lockup ? d[@"contentId"] : d[@"videoId"];
    if (tile) vid = [TRJSONUtils stringFromJSON:d keyPath:@"onSelectCommand.watchEndpoint.videoId"];
    if (![vid isKindOfClass:[NSString class]] || [vid length] != 11) return nil;

    NSString *title, *author, *durationText, *label, *viewText;
    if (tile) {
        // TV (TVHTML5) layout, as used by the authenticated feeds (same paths as Lincoln)
        NSString *lines = @"metadata.tileMetadataRenderer.lines";
        title = TRCFirstString(d, @[@"metadata.tileMetadataRenderer.title.simpleText"]);
        author = TRCFirstString(d, @[[lines stringByAppendingString:@"[0].lineRenderer.items[0].lineItemRenderer.text.simpleText"]]);
        durationText = TRCFirstString(d, @[@"header.tileHeaderRenderer.thumbnailOverlays[0].thumbnailOverlayTimeStatusRenderer.text.simpleText"]);
        label = TRCFirstString(d, @[[lines stringByAppendingString:@"[1].lineRenderer.items[0].lineItemRenderer.text.accessibility.accessibilityData.label"]]);
        viewText = TRCFirstString(d, @[[lines stringByAppendingString:@"[1].lineRenderer.items[0].lineItemRenderer.text.simpleText"]]);
    } else if (plist) {
        title = TRCFirstString(d, @[@"title.runs[0].text", @"title.simpleText"]);
        author = TRCFirstString(d, @[@"shortBylineText.runs[0].text", @"longBylineText.runs[0].text"]);
        durationText = TRCFirstString(d, @[@"lengthText.simpleText", @"lengthText.runs[0].text"]);
        label = TRCFirstString(d, @[@"title.accessibility.accessibilityData.label"]);
        viewText = TRCFirstString(d, @[@"videoInfo.runs[0].text"]);
        if (![durationText length] && [d[@"lengthSeconds"] length]) {
            long s = [d[@"lengthSeconds"] longLongValue];
            durationText = [NSString stringWithFormat:@"%ld:%02ld", s / 60, s % 60];
        }
    } else if (lockup) {
        NSString *base = @"metadata.lockupMetadataViewModel.metadata.contentMetadataViewModel.metadataRows";
        title = TRCFirstString(d, @[@"metadata.lockupMetadataViewModel.title.content"]);
        author = TRCFirstString(d, @[[base stringByAppendingString:@"[0].metadataParts[0].text.content"]]);
        durationText = TRCFirstString(d, @[
            @"contentImage.thumbnailViewModel.overlays[0].thumbnailOverlayBadgeViewModel.thumbnailBadges[0].thumbnailBadgeViewModel.text",
            @"contentImage.thumbnailViewModel.overlays[0].thumbnailBottomOverlayViewModel.badges[0].thumbnailBadgeViewModel.text"]);
        label = TRCFirstString(d, @[@"rendererContext.accessibilityContext.label"]);
        viewText = TRCFirstString(d, @[[base stringByAppendingString:@"[0].metadataParts[1].text.content"]]);
    } else {
        BOOL ctx = [type isEqualToString:@"videoWithContextRenderer"];
        title = TRCFirstString(d, ctx ? @[@"headline.runs[0].text", @"headline.simpleText"]
                                      : @[@"title.runs[0].text", @"title.simpleText"]);
        author = TRCFirstString(d, @[@"shortBylineText.runs[0].text", @"longBylineText.runs[0].text", @"ownerText.runs[0].text"]);
        durationText = TRCFirstString(d, @[@"lengthText.runs[0].text", @"lengthText.simpleText"]);
        label = TRCFirstString(d, ctx ? @[@"headline.accessibility.accessibilityData.label"]
                                      : @[@"title.accessibility.accessibilityData.label"]);
        viewText = TRCFirstString(d, @[@"viewCountText.simpleText", @"viewCountText.runs[0].text",
                                       @"shortViewCountText.simpleText", @"shortViewCountText.runs[0].text"]);
    }
    if (![title length] || [title isEqualToString:@"[Deleted video]"]) return nil;

    // The accessibility label is "<title> by <author> 35,908 views 5 days ago 4 minutes, 20 seconds"
    unsigned int views = 0;
    NSDate *date = nil;
    if ([label length]) {
        NSArray *parts = [label componentsSeparatedByString:@" "];
        for (NSUInteger i = 1; i < [parts count]; i++) {
            if ([[parts[i] lowercaseString] isEqualToString:@"views"]) {
                views = TRCParseCount(parts[i - 1]);
                NSMutableString *when = [NSMutableString string];
                for (NSUInteger j = i + 1; j < [parts count]; j++) {
                    NSString *p = [parts[j] stringByReplacingOccurrencesOfString:@"," withString:@""];
                    [when appendFormat:@"%@ ", p];
                    if ([[p lowercaseString] isEqualToString:@"ago"]) break;
                }
                if ([when hasSuffix:@"ago "]) {
                    date = [TRJSONUtils dateFromTimeAgo:[when stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]];
                }
                break;
            }
        }
    }
    if (!views && [viewText length]) views = TRCParseCount(viewText);

    long dur = [durationText length] ? [TRJSONUtils secondsFromDurationText:durationText] : 0;
    if (dur < 0) dur = 0;

    return @{ @"id": vid, @"title": title, @"author": author ?: @"", @"views": @(views),
              @"duration": @(dur), @"date": date ?: [NSDate date] };
}

static void TRCCollect(id node, NSMutableArray *out, NSMutableSet *seen) {
    if ([node isKindOfClass:[NSArray class]]) {
        for (id v in node) TRCCollect(v, out, seen);
        return;
    }
    if (![node isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *d = node;
    static NSArray *keys = nil;
    if (!keys) keys = [@[@"videoWithContextRenderer", @"compactVideoRenderer", @"videoRenderer", @"gridVideoRenderer",
                         @"playlistVideoRenderer", @"tileRenderer"] retain];
    for (NSString *k in keys) {
        if ([d[k] isKindOfClass:[NSDictionary class]]) {
            NSDictionary *item = TRCParseItem(k, d[k]);
            if (item && ![seen containsObject:item[@"id"]]) { [seen addObject:item[@"id"]]; [out addObject:item]; }
            return;
        }
    }
    if ([d[@"contentType"] isEqual:@"LOCKUP_CONTENT_TYPE_VIDEO"] && d[@"contentId"]) {
        NSDictionary *item = TRCParseItem(@"lockupViewModel", d);
        if (item && ![seen containsObject:item[@"id"]]) { [seen addObject:item[@"id"]]; [out addObject:item]; }
        return;
    }
    for (id v in [d allValues]) TRCCollect(v, out, seen);
}

static NSString *TRCFindContinuation(id node) {
    if ([node isKindOfClass:[NSArray class]]) {
        for (id v in node) { NSString *t = TRCFindContinuation(v); if (t) return t; }
    } else if ([node isKindOfClass:[NSDictionary class]]) {
        NSDictionary *cc = node[@"continuationCommand"];
        if ([cc isKindOfClass:[NSDictionary class]] && [cc[@"token"] isKindOfClass:[NSString class]]) return cc[@"token"];
        NSDictionary *nc = node[@"nextContinuationData"]; // TV layout
        if ([nc isKindOfClass:[NSDictionary class]] && [nc[@"continuation"] isKindOfClass:[NSString class]]) return nc[@"continuation"];
        for (id v in [node allValues]) { NSString *t = TRCFindContinuation(v); if (t) return t; }
    }
    return nil;
}

#pragma mark - Building YTVideo

static NSArray *TRCReferences(NSURL *url, unsigned int duration) {
    // We don't know what the framework's "profile" numbers map to, so offer the
    // same URL under each of them; whichever one it asks for resolves.
    Class refClass = NSClassFromString(@"YTVideoReference");
    NSMutableArray *refs = [NSMutableArray array];
    for (int profile = 0; profile <= 7; profile++) {
        id ref = [[[refClass alloc] initWithContentURL:url duration:duration profile:profile] autorelease];
        if (ref) [refs addObject:ref];
    }
    return refs;
}

static id TRCMakeVideo(NSString *vid, NSString *title, NSString *author, unsigned int views,
                       unsigned int duration, NSDate *date, NSString *desc, NSURL *streamURL) {
    NSURL *content = streamURL ?: [NSURL URLWithString:[NSString stringWithFormat:@"http://%@/%@", kTRCResolveHost, vid]];
    NSURL *thumb = [NSURL URLWithString:[NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/hqdefault.jpg", vid]];
    NSURL *info = [NSURL URLWithString:[NSString stringWithFormat:@"https://www.youtube.com/watch?v=%@", vid]];
    NSURL *comments = [NSURL URLWithString:[NSString stringWithFormat:@"http://gdata.youtube.com/feeds/api/videos/%@/comments", vid]];
    Class vc = NSClassFromString(@"YTVideo");
    SEL full = @selector(initWithID:title:dateUpdated:dateAdded:videoReferences:infoURL:videoDescription:category:tags:author:thumbnailURL:numLikes:numDislikes:numberOfViews:batchStatus:commentsURL:editURL:ratingsURL:captionsURL:shortID:unplayable:isProcessing:privacy:restrictedCountries:);
    if ([vc instancesRespondToSelector:full]) {
        YTVideo *v = [[vc alloc] initWithID:vid title:title dateUpdated:date dateAdded:date videoReferences:TRCReferences(content, duration)
                                     infoURL:info videoDescription:desc ?: @"" category:@"" tags:@[] author:author thumbnailURL:thumb
                                    numLikes:0 numDislikes:0 numberOfViews:views batchStatus:0 commentsURL:comments editURL:nil ratingsURL:nil
                                 captionsURL:nil shortID:vid unplayable:nil isProcessing:NO privacy:0 restrictedCountries:nil];
        return [v autorelease];
    }
    // older YouTube frameworks (iOS 4) have a shorter initializer: find it and fill each part by its name
    static SEL initSel = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        unsigned n = 0; Method *ms = class_copyMethodList(vc, &n);
        unsigned best = 0;
        for (unsigned i = 0; i < n; i++) {
            NSString *nm = NSStringFromSelector(method_getName(ms[i]));
            if (![nm hasPrefix:@"initWithID:title:"]) continue;
            unsigned parts = (unsigned)[[nm componentsSeparatedByString:@":"] count];
            if (parts > best) { best = parts; initSel = method_getName(ms[i]); }
        }
        free(ms);
        NSLog(@"[TubeReplacerClassic] YTVideo initializer: %@", initSel ? NSStringFromSelector(initSel) : @"none found");
    });
    if (!initSel) return nil;
    NSDictionary *vals = @{ @"ID": vid, @"title": title ?: @"", @"dateUpdated": date ?: [NSDate date], @"dateAdded": date ?: [NSDate date],
                            @"videoReferences": TRCReferences(content, duration) ?: @[], @"infoURL": info, @"videoDescription": desc ?: @"",
                            @"description": desc ?: @"", @"category": @"", @"tags": @[], @"author": author ?: @"", @"thumbnailURL": thumb,
                            @"numberOfViews": @(views), @"viewCount": @(views), @"commentsURL": comments, @"shortID": vid, @"duration": @(duration),
                            // iPhone OS 3's framework still has the star ratings
                            @"minRating": @1, @"maxRating": @5, @"rating": @0, @"numberOfRatings": @0 };
    id obj = [vc alloc];
    NSMethodSignature *sig = [obj methodSignatureForSelector:initSel];
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    [inv setTarget:obj]; [inv setSelector:initSel];
    NSArray *keys = [NSStringFromSelector(initSel) componentsSeparatedByString:@":"];
    for (NSUInteger i = 0; i + 2 < [sig numberOfArguments] && i < [keys count]; i++) {
        NSString *k = keys[i];
        if (i == 0 && [k hasPrefix:@"initWith"]) k = [k substringFromIndex:8];
        id v = vals[k];
        const char *t = [sig getArgumentTypeAtIndex:i + 2];
        while (*t && strchr("rnNoORV", *t)) t++;
        NSUInteger at = i + 2;
        if (*t == '@') { id o = [v isKindOfClass:[NSNumber class]] ? nil : v; [inv setArgument:&o atIndex:at]; }
        else if (*t == 'c' || *t == 'C' || *t == 'B') { char c = 0; [inv setArgument:&c atIndex:at]; }
        else if (*t == 'i' || *t == 'I' || *t == 'l' || *t == 'L') { int x = [v isKindOfClass:[NSNumber class]] ? [v intValue] : 0; [inv setArgument:&x atIndex:at]; }
        else if (*t == 'q' || *t == 'Q') { long long x = [v isKindOfClass:[NSNumber class]] ? [v longLongValue] : 0; [inv setArgument:&x atIndex:at]; }
        else if (*t == 'f') { float x = [v isKindOfClass:[NSNumber class]] ? [v floatValue] : 0; [inv setArgument:&x atIndex:at]; }
        else if (*t == 'd') { double x = [v isKindOfClass:[NSNumber class]] ? [v doubleValue] : 0; [inv setArgument:&x atIndex:at]; }
        else { NSLog(@"[TubeReplacerClassic] YTVideo initializer: part %@ has type %s", k, t); [obj release]; return nil; }
    }
    [inv invoke];
    id v = nil; [inv getReturnValue:&v];
    return [v autorelease];
}

#pragma mark - Stream URL resolution

// Pick a progressive MP4 (H.264/AAC) from a player response, falling back to HLS.
static NSURL *TRCStreamFromPlayer(NSDictionary *json) {
    NSArray *formats = [TRJSONUtils arrayFromJSON:json keyPath:@"streamingData.formats"];
    NSString *best = nil;
    for (NSDictionary *f in formats) {
        if (![f isKindOfClass:[NSDictionary class]]) continue;
        NSString *url = f[@"url"];
        NSString *mime = f[@"mimeType"];
        if (![url length] || ![mime hasPrefix:@"video/mp4"]) continue;
        if ([mime rangeOfString:@"avc1"].location == NSNotFound) continue;
        if ([[f[@"itag"] description] isEqualToString:@"18"]) { best = url; break; }
        if (!best) best = url;
    }
    if (!best) best = [TRJSONUtils stringFromJSON:json keyPath:@"streamingData.hlsManifestUrl"];
    return best ? [NSURL URLWithString:best] : nil;
}

// the 360p muxed H.264 stream of a player answer (itag 18; on iOS 3 / 4 a Baseline one, the only kind old devices play)
static NSDictionary *TRCPick360(NSDictionary *json) {
    BOOL old = kCFCoreFoundationVersionNumber < 675.0;
    NSDictionary *pick = nil;
    for (NSDictionary *f in [TRJSONUtils arrayFromJSON:json keyPath:@"streamingData.formats"] ?: @[]) {
        if (![f isKindOfClass:[NSDictionary class]] || ![f[@"url"] length]) continue;
        NSString *mime = [f[@"mimeType"] description];
        if ([mime rangeOfString:@"avc1"].location == NSNotFound) continue;
        if ([[f[@"itag"] description] isEqualToString:@"18"]) { pick = f; break; }
        if (old && [mime rangeOfString:@"avc1.42"].location == NSNotFound) continue;
        if (!pick) pick = f;
    }
    return pick;
}

// ---- the devices the tweak's player requests speak as (TubeX's way): picked again for each video and after a bot check ----
static const struct { const char *model, *version, *ua; } kTRCIOS[] = {
    { "iPhone16,2", "18.3.2.22D82", "18_3_2" }, { "iPhone16,1", "18.1.1.22B91", "18_1_1" }, { "iPhone15,3", "17.6.1.21G93", "17_6_1" },
    { "iPhone17,1", "18.2.1.22C161", "18_2_1" }, { "iPhone15,2", "18.0.22A3354", "18_0" }, { "iPhone14,5", "17.5.1.21F90", "17_5_1" },
};
static const char *kTRCTizen[] = { "6.0", "5.5", "6.5" };
static const struct { const char *os, *safari; } kTRCVision[] = { { "1.0.21N305", "17.4" }, { "1.1.21O211", "17.4" }, { "1.2.21O589", "17.5" }, { "2.0.22N320", "18.0" } };
static const struct { const char *version; int sdk; } kTRCAndroid[] = { { "11", 30 }, { "12", 31 }, { "13", 33 }, { "14", 34 } };
static int gTRCDevIOS = 0, gTRCDevTV = 0, gTRCDevVision = 0, gTRCDevAndroid = 0;
static void TRCPickDevice(void) {
    @synchronized ([NSNumber class]) { gTRCDevIOS = arc4random() % 6; gTRCDevTV = arc4random() % 3; gTRCDevVision = arc4random() % 4; gTRCDevAndroid = arc4random() % 4; }
}
static NSString *TRCUserAgent(int c) {
    int i, t, v, a;
    @synchronized ([NSNumber class]) { i = gTRCDevIOS; t = gTRCDevTV; v = gTRCDevVision; a = gTRCDevAndroid; }
    switch (c) {
        case 5: return [NSString stringWithFormat:@"com.google.ios.youtube/20.10.4 (%s; U; CPU iOS %s like Mac OS X;)", kTRCIOS[i].model, kTRCIOS[i].ua];
        case 7: return [NSString stringWithFormat:@"Mozilla/5.0 (SMART-TV; Linux; Tizen %s) AppleWebKit/537.36 (KHTML, like Gecko) SamsungBrowser/4.0 Chrome/76.0.3809.146 TV Safari/537.36", kTRCTizen[t]];
        case 3: return [NSString stringWithFormat:@"com.google.android.youtube/20.10.38 (Linux; U; Android %s) gzip", kTRCAndroid[a].version];
        case 101: return [NSString stringWithFormat:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/%s Safari/605.1.15", kTRCVision[v].safari];
        default: return @"Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36";
    }
}

// the original audio only (the classic player plays the first audio track, often a dubbed language); for the local streams
static NSString *TRCAudioText(NSDictionary *f) {
    NSMutableString *t = [NSMutableString string];
    NSDictionary *at = [f[@"audioTrack"] isKindOfClass:[NSDictionary class]] ? f[@"audioTrack"] : nil;
    for (NSString *k in @[@"displayName", @"id"]) if (at[k]) [t appendFormat:@" %@", at[k]];
    if ([f[@"url"] isKindOfClass:[NSString class]]) [t appendFormat:@" %@", [f[@"url"] stringByReplacingOccurrencesOfString:@"%3D" withString:@"="]];
    if (f[@"xtags"]) [t appendFormat:@" %@", f[@"xtags"]];
    return [t lowercaseString];
}
static NSDictionary *TRCOriginalAudio(NSDictionary *j) {
    @try {
        NSDictionary *sd = [j isKindOfClass:[NSDictionary class]] ? j[@"streamingData"] : nil;
        NSArray *af = [sd isKindOfClass:[NSDictionary class]] ? sd[@"adaptiveFormats"] : nil;
        if (![af isKindOfClass:[NSArray class]] || ![af count]) return j;
        BOOL (^isAudio)(NSDictionary *) = ^BOOL(NSDictionary *f) { return [f isKindOfClass:[NSDictionary class]] && [[f[@"mimeType"] description] hasPrefix:@"audio/"] && f[@"audioTrack"]; };
        BOOL (^isOrig)(NSDictionary *) = ^BOOL(NSDictionary *f) { return [TRCAudioText(f) rangeOfString:@"original"].location != NSNotFound; };
        BOOL (^isDub)(NSDictionary *) = ^BOOL(NSDictionary *f) {
            NSString *t = TRCAudioText(f);
            return ([f[@"audioTrack"][@"isAutoDubbed"] respondsToSelector:@selector(boolValue)] && [f[@"audioTrack"][@"isAutoDubbed"] boolValue])
                || [t rangeOfString:@"dubbed"].location != NSNotFound || [t rangeOfString:@"acont=descriptive"].location != NSNotFound || [t rangeOfString:@"acont=secondary"].location != NSNotFound;
        };
        BOOL anyOrig = NO;
        for (NSDictionary *f in af) if (isAudio(f) && isOrig(f)) { anyOrig = YES; break; }
        NSMutableArray *keep = [NSMutableArray array];
        NSUInteger dropped = 0;
        for (NSDictionary *f in af) {
            if (isAudio(f) && (anyOrig ? !isOrig(f) : isDub(f))) { dropped++; continue; }
            [keep addObject:f];
        }
        if (!dropped) return j;
        NSMutableDictionary *msd = [[sd mutableCopy] autorelease]; [msd setObject:keep forKey:@"adaptiveFormats"];
        NSMutableDictionary *mj = [[j mutableCopy] autorelease]; [mj setObject:msd forKey:@"streamingData"];
        NSLog(@"[TubeReplacer] audio: original audio kept, %lu dubbed / other-language stream(s) dropped", (unsigned long)dropped);
        return mj;
    } @catch (NSException *e) {}
    return j;
}
// a playable answer (status OK with streams); *bot: refused with "confirm you're not a bot"
static BOOL TRCPlayable(NSDictionary *j, BOOL *bot) {
    if (bot) *bot = NO;
    NSDictionary *ps = [j isKindOfClass:[NSDictionary class]] ? j[@"playabilityStatus"] : nil;
    NSString *st = [ps isKindOfClass:[NSDictionary class]] && [ps[@"status"] isKindOfClass:[NSString class]] ? ps[@"status"] : nil;
    NSString *rs = [ps isKindOfClass:[NSDictionary class]] && [ps[@"reason"] isKindOfClass:[NSString class]] ? ps[@"reason"] : nil;
    if ([st isEqualToString:@"OK"] && [j[@"streamingData"] isKindOfClass:[NSDictionary class]]) return YES;
    if (bot && [rs length] && [rs rangeOfString:@"bot"].location != NSNotFound) *bot = YES;
    return NO;
}

// ---- web calls (the main tweak's TubeX way), as one of the devices above ----
static NSString *gTRCVisitor = nil;
static NSDictionary *TRCTXCallTok(NSString *endpoint, NSDictionary *body, int c, NSString *token);
static NSDictionary *TRCTXCall(NSString *endpoint, NSDictionary *body, int c) { return TRCTXCallTok(endpoint, body, c, nil); }
// token: an OAuth access token to send as Bearer (signed-in calls), or nil
static NSDictionary *TRCTXCallTok(NSString *endpoint, NSDictionary *body, int c, NSString *token) {
    NSString *lang = [[NSLocale preferredLanguages] count] ? [[[NSLocale preferredLanguages] objectAtIndex:0] substringToIndex:2] : @"en";
    NSString *gl = [[NSLocale currentLocale] objectForKey:NSLocaleCountryCode] ?: @"US";
    NSMutableDictionary *client = [NSMutableDictionary dictionaryWithObjectsAndKeys:lang, @"hl", gl, @"gl", nil];
    int i, t, v, a;
    @synchronized ([NSNumber class]) { i = gTRCDevIOS; t = gTRCDevTV; v = gTRCDevVision; a = gTRCDevAndroid; }
    if (c == 5) [client addEntriesFromDictionary:@{ @"clientName": @"IOS", @"clientVersion": @"20.10.4", @"deviceMake": @"Apple", @"deviceModel": [NSString stringWithUTF8String:kTRCIOS[i].model],
                                                    @"osName": @"iPhone", @"osVersion": [NSString stringWithUTF8String:kTRCIOS[i].version] }];
    else if (c == 101) [client addEntriesFromDictionary:@{ @"clientName": @"VISIONOS", @"clientVersion": @"0.1", @"deviceMake": @"Apple", @"deviceModel": @"RealityDevice14,1",
                                                           @"osName": @"visionOS", @"osVersion": [NSString stringWithUTF8String:kTRCVision[v].os] }];
    else if (c == 3) [client addEntriesFromDictionary:@{ @"clientName": @"ANDROID", @"clientVersion": @"20.10.38", @"androidSdkVersion": @(kTRCAndroid[a].sdk),
                                                         @"osName": @"Android", @"osVersion": [NSString stringWithUTF8String:kTRCAndroid[a].version] }];
    else if (c == 7) [client addEntriesFromDictionary:@{ @"clientName": @"TVHTML5", @"clientVersion": @"7.20250209.19.00", @"platform": @"TV", @"deviceMake": @"Samsung",
                                                         @"deviceModel": @"SmartTV", @"osName": @"Tizen", @"osVersion": [NSString stringWithUTF8String:kTRCTizen[t]] }];
    else [client addEntriesFromDictionary:@{ @"clientName": @"WEB", @"clientVersion": @"2.20250312.04.00" }];
    if ([gTRCVisitor length]) client[@"visitorData"] = gTRCVisitor;
    NSMutableDictionary *b = [NSMutableDictionary dictionaryWithDictionary:body];
    b[@"context"] = @{ @"client": client };
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"https://www.youtube.com/youtubei/v1/%@?prettyPrint=false", endpoint]]
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20.0];
    [req setHTTPMethod:@"POST"];
    [req setHTTPBody:[NSJSONSerialization dataWithJSONObject:b options:0 error:nil]];
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:TRCUserAgent(c) forHTTPHeaderField:@"User-Agent"];
    [req setValue:[NSString stringWithFormat:@"%d", c] forHTTPHeaderField:@"X-YouTube-Client-Name"];
    [req setValue:client[@"clientVersion"] forHTTPHeaderField:@"X-YouTube-Client-Version"];
    [req setValue:@"https://www.youtube.com" forHTTPHeaderField:@"Origin"];
    [req setValue:lang forHTTPHeaderField:@"Accept-Language"];
    if ([gTRCVisitor length]) [req setValue:gTRCVisitor forHTTPHeaderField:@"X-Goog-Visitor-Id"];
    if ([token length]) TRCAuthorizeWebRequest(req); // the account's cookies (web sign-in) or its OAuth token
    NSInteger code = 0;
    NSData *d = TRCSend(req, NULL, &code, NULL);
    if ([token length]) NSLog(@"[TubeReplacerClassic] web %@ (signed in) -> %ld, %lu bytes", endpoint, (long)code, (unsigned long)[d length]);
    id j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    if (![j isKindOfClass:[NSDictionary class]]) return nil;
    NSString *nv = [TRJSONUtils stringFromJSON:j keyPath:@"responseContext.visitorData"];
    if ([nv length] && ![gTRCVisitor isEqualToString:nv]) { [gTRCVisitor release]; gTRCVisitor = [nv copy]; }
    if ([endpoint isEqualToString:@"player"]) {
        j = TRCOriginalAudio(j);
        NSString *vid = [body[@"videoId"] isKindOfClass:[NSString class]] ? body[@"videoId"] : nil;
        if (vid && c != 7 && c != 1) TRMuxRememberPlayer(vid, j, TRCUserAgent(c)); // plain links: the local streams can use it
    }
    return j;
}

// the player as the YouTube app asks (the plain-link Android VR / iOS / visionOS clients)
static NSDictionary *TRCSyncPlayerRequest(NSString *vid, YoutubeClientType *client) {
    NSData *body = [TRRequestBuilder playerBodyWithVideoId:vid poToken:nil signatureTimestamp:nil client:client];
    NSMutableURLRequest *req = TRCMakeRequest(@"player", body, client, YES);
    [req setTimeoutInterval:15.0];
    NSInteger code = 0;
    NSData *data = nil;
    if (TRTLSAvailable()) data = TRTLSSendRequest(req, &code);
    id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![json isKindOfClass:[NSDictionary class]]) {
        // the system's networking (newer iOS), without the app's cookies
        NSMutableURLRequest *r2 = [[req mutableCopy] autorelease];
        [r2 setHTTPShouldHandleCookies:NO];
        NSHTTPURLResponse *resp = nil;
        data = [NSURLConnection sendSynchronousRequest:r2 returningResponse:&resp error:nil];
        json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    }
    if (![json isKindOfClass:[NSDictionary class]]) json = nil;
    NSLog(@"[TubeReplacerClassic] player (%@) for %@ the YouTube app's way: %@ (%@)", client.name ?: @"?", vid,
          json ? ([TRJSONUtils stringFromJSON:json keyPath:@"playabilityStatus.status"] ?: @"?") : @"no answer",
          [TRJSONUtils stringFromJSON:json keyPath:@"playabilityStatus.reason"] ?: @"-");
    if (TRCPlayable(json, NULL)) {
        json = TRCOriginalAudio(json);
        TRMuxRememberPlayer(vid, json, client.useragent);
    }
    return json;
}

// "tubex" / "visionos_tubex" stream setting
static BOOL TRCTubeXMode(void) {
    NSString *t = TRCPrefs()[@"StreamType"];
    return [t isEqualToString:@"tubex"] || [t isEqualToString:@"visionos_tubex"];
}
// TubeX's player round: the iOS, visionOS and Android players as freshly picked devices with a new visitor id; refused as a
// bot by all, once more as other devices
static NSDictionary *TRCTubeXPlayer(NSString *vid) {
    for (int round = 0; round < 2; round++) {
        if (round) {
            NSLog(@"[TubeReplacerClassic] TubeX player %@: refused as a bot, asking again as other devices", vid);
            TRCPickDevice();
            [gTRCVisitor release]; gTRCVisitor = nil;
        }
        if (![gTRCVisitor length]) TRCTXCall(@"visitor_id", @{}, 1);
        BOOL allBot = YES;
        for (NSNumber *cn in @[@5, @101, @3]) {
            int c = [cn intValue];
            NSDictionary *j = TRCTXCall(@"player", @{ @"videoId": vid, @"contentCheckOk": @YES, @"racyCheckOk": @YES }, c);
            BOOL bot = NO;
            BOOL ok = TRCPlayable(j, &bot);
            NSLog(@"[TubeReplacerClassic] TubeX player %@ client %d: %@ (%@)", vid, c, j ? ([TRJSONUtils stringFromJSON:j keyPath:@"playabilityStatus.status"] ?: @"?") : @"no answer",
                  [TRJSONUtils stringFromJSON:j keyPath:@"playabilityStatus.reason"] ?: @"-");
            if (ok) return @{ @"j": j, @"ua": TRCUserAgent(c) };
            if (!bot) allBot = NO;
        }
        if (!allBot) break;
    }
    return nil;
}

static int TRCWantedHeight(void) {
    id q = TRCPrefs()[@"ClassicQuality"];
    int h = [q respondsToSelector:@selector(intValue)] ? [q intValue] : 360;
    return h > 0 ? h : 360;
}
static NSURL *TRCHDStream(NSString *vid, int want) {
    @try {
        if (![gTRCVisitor length]) TRCTXCall(@"visitor_id", @{}, 1);
        NSDictionary *j = nil;
        for (int a = 0; a < 3; a++) {
            j = TRCTXCall(@"player", @{ @"videoId": vid, @"contentCheckOk": @YES, @"racyCheckOk": @YES }, 101);
            if ([[TRJSONUtils stringFromJSON:j keyPath:@"playabilityStatus.status"] isEqualToString:@"OK"]) break;
            [gTRCVisitor release]; gTRCVisitor = nil; j = nil;
            TRCPickDevice();
            [NSThread sleepForTimeInterval:0.4 * (a + 1)];
        }
        if (!j) { NSLog(@"[TubeReplacerClassic] HD: no visionOS answer for %@", vid); return nil; }
        NSDictionary *bestV = nil, *bestA = nil;
        for (NSDictionary *f in [TRJSONUtils arrayFromJSON:j keyPath:@"streamingData.adaptiveFormats"] ?: @[]) {
            if (![f isKindOfClass:[NSDictionary class]] || ![f[@"url"] length] || ![f[@"initRange"] isKindOfClass:[NSDictionary class]] || ![f[@"indexRange"] isKindOfClass:[NSDictionary class]]) continue;
            NSString *mime = f[@"mimeType"];
            if ([mime hasPrefix:@"video/mp4"] && [mime rangeOfString:@"avc1"].location != NSNotFound) {
                int h = [f[@"height"] intValue];
                if (h <= want && (!bestV || h > [bestV[@"height"] intValue])) bestV = f;
            } else if ([mime hasPrefix:@"audio/mp4"] && [mime rangeOfString:@"mp4a"].location != NSNotFound) {
                if (!bestA || [[f[@"itag"] description] isEqualToString:@"140"]) bestA = f;
            }
        }
        if (!bestV || !bestA) { NSLog(@"[TubeReplacerClassic] HD: no %dp H.264 stream for %@", want, vid); return nil; }
        NSString *why = nil;
        NSString *master = TRHLSRemuxCreate(@[ bestV ], bestA, TRCUserAgent(101), nil, &why);
        NSLog(@"[TubeReplacerClassic] HD: %@ %@p -> %@", vid, bestV[@"height"], master ?: why);
        return master ? [NSURL URLWithString:master] : nil;
    } @catch (NSException *e) { NSLog(@"[TubeReplacerClassic] HD: %@", e); }
    return nil;
}

static NSMutableDictionary *TRCFailures(void) {
    static NSMutableDictionary *t = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ t = [[NSMutableDictionary alloc] init]; });
    return t;
}

// ---- the 360p stream for the local route (the player asks for it through 127.0.0.1): {url, ua, length} ----
static NSDictionary *TRCPlain360(NSString *vid) {
    NSDictionary *(^entry)(NSDictionary *, NSString *) = ^NSDictionary *(NSDictionary *f, NSString *ua) {
        return @{ @"url": f[@"url"], @"ua": ua ?: @"", @"length": @([f[@"contentLength"] longLongValue]) };
    };
    if (TRCTubeXMode()) {
        NSDictionary *tx = TRCTubeXPlayer(vid);
        NSDictionary *f = tx ? TRCPick360(tx[@"j"]) : nil;
        if (f) return entry(f, tx[@"ua"]);
    }
    for (YoutubeClientType *c in @[[YoutubeClientType androidVrClient], [YoutubeClientType iosClient], [YoutubeClientType visionOSClient]]) {
        NSDictionary *j = TRCSyncPlayerRequest(vid, c);
        NSDictionary *f = TRCPick360(j);
        NSLog(@"[TubeReplacerClassic] player (%@) for %@: %@", c.name ?: @"?", vid, f ? [NSString stringWithFormat:@"itag %@", f[@"itag"]]
              : (j ? ([TRJSONUtils stringFromJSON:j keyPath:@"playabilityStatus.status"] ?: @"no 360p stream") : @"no answer"));
        if (f) return entry(f, c.useragent);
    }
    NSString *ua = nil;
    NSDictionary *j = TRBotCheckPlayer(vid, &ua);
    NSDictionary *f = TRCPick360(j);
    NSLog(@"[TubeReplacerClassic] bot check player for %@: %@", vid, f ? [NSString stringWithFormat:@"itag %@", f[@"itag"]] : @"no 360p stream");
    return f ? entry(f, ua) : nil;
}

// ---- TubeRepair Local (the converter on iPhone OS 3 / iOS 4: YouTube's streams as Baseline 360p HLS made on the device) ----
static BOOL TRCLocalConverterUsable(void) {
    static NSTimeInterval checkedAt = 0;
    static BOOL ffmpeg = NO, running = NO, ffLogged = NO;
    if (kCFCoreFoundationVersionNumber >= 675.0) return NO; // iOS 5+: not installed there (see postinst)
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - checkedAt < 30) return ffmpeg && running;
    checkedAt = now;
    ffmpeg = [[NSFileManager defaultManager] isExecutableFileAtPath:@"/usr/bin/ffmpeg"];
    if (!ffmpeg) {
        if (!ffLogged) { ffLogged = YES; NSLog(@"[TubeReplacerClassic] TubeRepair Local not used: /usr/bin/ffmpeg is not installed"); }
        return NO;
    }
    NSURLRequest *r = [NSURLRequest requestWithURL:[NSURL URLWithString:@"http://127.0.0.1:4000/"] cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:3.0];
    NSHTTPURLResponse *resp = nil;
    NSData *d = [NSURLConnection sendSynchronousRequest:r returningResponse:&resp error:nil];
    BOOL now2 = d != nil && [resp statusCode] == 200;
    if (now2 != running || !checkedAt) NSLog(@"[TubeReplacerClassic] TubeRepair Local server on 127.0.0.1:4000: %@", now2 ? @"running" : @"not running");
    running = now2;
    return running;
}
// TubeRepair Local's own settings, kept as this tweak needs them: videos straight from YouTube, HLS, nothing prefetched or shared
static void TRCPinLocalConverterSettings(void) {
    @try {
        if (kCFCoreFoundationVersionNumber >= 675.0 || ![[NSFileManager defaultManager] fileExistsAtPath:@"/usr/bin/tuberepaird"]) return;
        NSString *p = @"/var/mobile/Library/Preferences/dev.tuberepair.local.plist";
        NSMutableDictionary *d = [NSMutableDictionary dictionaryWithContentsOfFile:p] ?: [NSMutableDictionary dictionary];
        NSDictionary *want = @{ @"videoSource": @"direct", @"playback": @"hls", @"prefetch": @NO, @"allowLAN": @NO };
        BOOL changed = NO;
        for (NSString *k in want) if (![d[k] isEqual:want[k]]) { d[k] = want[k]; changed = YES; }
        if (changed) NSLog(@"[TubeReplacerClassic] TubeRepair Local set to convert only: %@", [d writeToFile:p atomically:YES] ? @"ok" : @"could not write its settings");
        else NSLog(@"[TubeReplacerClassic] TubeRepair Local settings: %@", d);
    } @catch (NSException *e) {}
}

// how long each video is (from the lists): the converter's HLS stream grows while it converts, so its length is set by hand
static NSMutableDictionary *gTRCDurations = nil;
static NSString *TRCDurationKey(NSString *u) {
    NSURL *url = [NSURL URLWithString:u];
    return url ? [NSString stringWithFormat:@"%@%@", [url host] ?: @"", [url path] ?: @""] : u;
}
static void TRCNoteDuration(NSString *key, unsigned int seconds) {
    if (![key length] || !seconds) return;
    @synchronized ([NSMutableDictionary class]) {
        if (!gTRCDurations) gTRCDurations = [[NSMutableDictionary alloc] init];
        if ([gTRCDurations count] > 400) [gTRCDurations removeAllObjects];
        gTRCDurations[key] = @(seconds);
    }
}
static NSNumber *TRCDurationFor(NSString *key) {
    @synchronized ([NSMutableDictionary class]) { return [[gTRCDurations[key] retain] autorelease]; }
}

static NSURL *TRCResolveStream(NSString *vid) {
    if (![vid length]) return nil;
    @synchronized (TRCStreamCache()) {
        NSURL *cached = TRCStreamCache()[vid];
        if (cached) return cached;
        // Don't re-block the UI on every access after a failure.
        NSDate *failedAt = TRCFailures()[vid];
        if (failedAt && -[failedAt timeIntervalSinceNow] < 30.0) return nil;
    }
    NSLog(@"[TubeReplacerClassic] resolving stream for %@", vid);
    TRCPickDevice();

    NSDictionary *prefs = TRCPrefs();
    NSString *type = prefs[@"StreamType"];
    NSURL *url = nil;
    BOOL own = NO;
    if ([type isEqualToString:@"tuberepair"]) {
        url = [NSURL URLWithString:[@"https://tuberepair.uptimetrackers.com/getvideo/" stringByAppendingString:vid]];
    } else if ([type isEqualToString:@"custom"] && [prefs[@"CustomStreamURL"] length]) {
        url = [NSURL URLWithString:[prefs[@"CustomStreamURL"] stringByReplacingOccurrencesOfString:@"%v" withString:vid]];
    } else {
        own = YES;
        // iPhone OS 3 / iOS 4: the on-device converter when it is there (a Baseline stream those devices can play)
        if (TRCLocalConverterUsable()) {
            NSString *pb = [NSString stringWithFormat:@"%08x%08x%08x%08x", arc4random(), arc4random(), arc4random(), arc4random()];
            url = [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:4000/iphone-hls/%@/index.m3u8?playback=%@", vid, pb]];
        }
        // the local route: answered at once, the stream is looked up when the player asks for it (no wait on the list)
        if (!url) {
            NSString *r = TRStreamRouteURLForHeight(vid, kCFCoreFoundationVersionNumber < 675.0 ? 360 : TRCWantedHeight());
            if (r) url = [NSURL URLWithString:r];
        }
    }
    if (!url && own) {
        // no local server: the stream right now
        NSDictionary *e = TRCPlain360(vid);
        NSString *p = e ? TRProxyStream(e[@"url"], e[@"ua"], [e[@"length"] longLongValue], [@"classic/" stringByAppendingString:vid], nil) : nil;
        if (e && !p) NSLog(@"[TubeReplacerClassic] player for %@: %@", vid, @"360p stream not proxied");
        if (p) url = [NSURL URLWithString:p];
        else if (e) url = [NSURL URLWithString:e[@"url"]];
        if (!url) { url = TRCHDStream(vid, 360); if (url) NSLog(@"[TubeReplacerClassic] stream for %@ through the local 360p stream", vid); }
        if (!url) {
            NSString *w = nil;
            NSString *m = TRVisionHLS(vid, TRCWantedHeight(), &w);
            if (m) url = [NSURL URLWithString:m];
            NSLog(@"[TubeReplacerClassic] bot check fallback for %@ -> %@", vid, url ?: (id)(w ?: @"nothing"));
        }
    }
    if (url) {
        NSLog(@"[TubeReplacerClassic] stream for %@ -> %@", vid, url);
        @synchronized (TRCStreamCache()) { TRCStreamCache()[vid] = url; [TRCFailures() removeObjectForKey:vid]; }
    } else {
        NSLog(@"[TubeReplacerClassic] could NOT resolve a playable stream for %@", vid);
        @synchronized (TRCStreamCache()) { TRCFailures()[vid] = [NSDate date]; }
    }
    return url;
}

%hook YTVideoReference

- (NSURL *)contentURL {
    NSURL *u = %orig;
    static int nl = 0;
    if (nl < 20) { nl++; NSLog(@"[TubeReplacerClassic] contentURL asked: %@", u); }
    if ([[u host] isEqualToString:kTRCResolveHost]) {
        NSString *vid = [u lastPathComponent];
        unsigned int dur = [self respondsToSelector:@selector(duration)] ? ((unsigned int (*)(id, SEL))objc_msgSend)(self, @selector(duration)) : 0;
        TRCNoteDuration(vid, dur);
        NSURL *real = TRCResolveStream(vid);
        if (real) { TRCNoteDuration(TRCDurationKey([real absoluteString]), dur); return real; }
    }
    return u;
}

%end

// The framework asks for a reference by "profile" (quality tier). We offer the same
// stream for every tier, but never let a lookup come back empty.
%hook YTVideo

- (id)bestVideoReference {
    static int nl = 0;
    if (nl < 10) { nl++; NSLog(@"[TubeReplacerClassic] bestVideoReference asked"); }
    id r = %orig;
    if (nl < 10) NSLog(@"[TubeReplacerClassic] bestVideoReference -> %@", r ? @"found" : @"none, using any");
    if (r) return r;
    return [self anyVideoReference];
}

- (id)videoReferenceForProfile:(int)profile {
    id r = %orig;
    if (r) return r;
    NSArray *refs = [self valueForKey:@"_videoReferences"];
    return [refs count] ? refs[0] : nil;
}

%end

// ---- the player (iPhone OS 3 - iOS 6 MediaPlayer): what it plays, the converter's HLS stream's length, held seeks ----
%hook YTMovieView
- (void)willShowForVideo:(id)video inList:(id)list orVideoID:(id)vid {
    NSLog(@"[TubeReplacerClassic] movie view: will show %@ (id %@)", [video respondsToSelector:@selector(ID)] ? [video performSelector:@selector(ID)] : video, vid);
    %orig;
}
- (void)didShow { NSLog(@"[TubeReplacerClassic] movie view: shown, loading the video"); %orig; }
- (void)_loadVideoFromURL:(BOOL)fromURL { NSLog(@"[TubeReplacerClassic] movie view: _loadVideoFromURL:%d", fromURL); %orig; NSLog(@"[TubeReplacerClassic] movie view: _loadVideoFromURL done"); }
- (void)_presentAlertForError:(id)error { NSLog(@"[TubeReplacerClassic] movie view: error %@", error); %orig; }
- (void)playbackStateDidChangeNotification:(NSNotification *)n {
    id st = [[n userInfo] objectForKey:@"MPAVControllerNewStateParameter"];
    if (st) NSLog(@"[TubeReplacerClassic] movie view: playback state %@", st);
    %orig;
}
%end

static NSString *gTRCPlayingPath = nil;   // what the player was last given
static int gTRCSavedPlaybackMode = -1;
static BOOL gTRCApplyingSeek = NO;
@class TRCPendingSeek;
static TRCPendingSeek *gTRCPendingSeek = nil;

// the video id of a converter stream (http://127.0.0.1:4000/iphone-hls/<id>/...), else nil
static NSString *TRCConverterVideo(NSString *path) {
    NSURL *u = path ? [NSURL URLWithString:path] : nil;
    if (![[u host] isEqualToString:@"127.0.0.1"] || [[u port] intValue] != 4000) return nil;
    NSArray *pc = [[u path] pathComponents];
    if ([pc count] < 3 || ![pc[1] isEqualToString:@"iphone-hls"]) return nil;
    return pc[2];
}
// whether the converter has the stream up to *t (1), not yet but is converting (0), or stopped short of it (-1).
// The whole video converted: *t is kept inside it.
static int TRCConverterHas(NSString *vid, double *t) {
    NSURLRequest *r = [NSURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:4000/iphone-hls/%@/status.txt", vid]]
                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:3.0];
    NSHTTPURLResponse *resp = nil;
    NSData *d = [NSURLConnection sendSynchronousRequest:r returningResponse:&resp error:nil];
    if (!d || ([resp respondsToSelector:@selector(statusCode)] && [resp statusCode] != 200)) return 1;
    NSString *s = [[[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] autorelease] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSArray *parts = [s componentsSeparatedByString:@"|"];
    if ([parts count] < 3) return 1;
    double have = [parts[0] doubleValue];
    int complete = [parts[1] intValue], converting = [parts[2] intValue];
    if (complete) { if (*t > have - 1) *t = fmax(have - 1, 0); return 1; }
    if (*t + 2 <= have) return 1;
    return converting ? 0 : -1;
}

// a seek past what the converter has made: held, and made once it is there
@interface TRCPendingSeek : NSObject {
@public
    id controller;
    double time;
    int options;
    NSDate *deadline;
    NSTimer *timer;
    NSString *vid;
}
- (void)poll:(NSTimer *)t;
- (void)cancel;
@end
@implementation TRCPendingSeek
- (void)cancel {
    [timer invalidate]; timer = nil;
    if (gTRCPendingSeek == self) { gTRCPendingSeek = nil; [self autorelease]; }
}
- (void)poll:(NSTimer *)t {
    if (gTRCPendingSeek != self) { [timer invalidate]; timer = nil; return; }
    NSString *now = TRCConverterVideo(gTRCPlayingPath);
    if (![now isEqualToString:vid] || [deadline timeIntervalSinceNow] < 0) {
        NSLog(@"[TubeReplacerClassic] held seek dropped (%@)", [now isEqualToString:vid] ? @"timed out" : @"another video");
        [self cancel];
        return;
    }
    double tt = time;
    int r = TRCConverterHas(vid, &tt);
    if (r == 0) return;
    if (r < 0) { NSLog(@"[TubeReplacerClassic] held seek dropped: transcoding stopped"); [self cancel]; return; }
    NSLog(@"[TubeReplacerClassic] applying held seek to %.1f s", tt);
    id c = [[controller retain] autorelease];
    int o = options;
    [self cancel];
    gTRCApplyingSeek = YES;
    ((void (*)(id, SEL, double, int))objc_msgSend)(c, @selector(setCurrentTime:options:), tt, o);
    gTRCApplyingSeek = NO;
}
- (void)dealloc { [controller release]; [deadline release]; [vid release]; [super dealloc]; }
@end

// YES: the seek is held (the original must not run)
static BOOL TRCHoldSeek(id controller, double t, int options) {
    if (gTRCApplyingSeek) return NO;
    NSString *vid = TRCConverterVideo(gTRCPlayingPath);
    if (!vid) return NO;
    [gTRCPendingSeek cancel];
    double tt = t;
    if (TRCConverterHas(vid, &tt) != 0) return NO;
    TRCPendingSeek *p = [[TRCPendingSeek alloc] init];
    p->controller = [controller retain]; p->time = t; p->options = options; p->vid = [vid copy];
    p->deadline = [[NSDate dateWithTimeIntervalSinceNow:120] retain];
    p->timer = [NSTimer scheduledTimerWithTimeInterval:0.5 target:p selector:@selector(poll:) userInfo:nil repeats:YES];
    gTRCPendingSeek = p; // released by -cancel
    NSLog(@"[TubeReplacerClassic] seek to %.1f s held until it is transcoded", t);
    return YES;
}

%hook MPVideoView
- (void)setMovieWithPath:(NSString *)path {
    [gTRCPendingSeek cancel];
    [gTRCPlayingPath release]; gTRCPlayingPath = [path copy];
    @try {
        id av = [NSClassFromString(@"MPAVController") respondsToSelector:@selector(sharedInstance)] ? [NSClassFromString(@"MPAVController") performSelector:@selector(sharedInstance)] : nil;
        if ([av respondsToSelector:@selector(playbackMode)] && [av respondsToSelector:@selector(setPlaybackMode:)]) {
            int mode = ((int (*)(id, SEL))objc_msgSend)(av, @selector(playbackMode));
            NSURL *u = [NSURL URLWithString:path ?: @""];
            NSString *pp = [u path] ?: path;
            BOOL hls = [[[pp pathExtension] lowercaseString] isEqualToString:@"m3u8"] || [pp hasPrefix:@"/iphone-hls/"];
            if (hls && mode != 1) {
                // HLS streams play in the streaming mode (the default one waits for the whole file)
                if (gTRCSavedPlaybackMode <= -1) gTRCSavedPlaybackMode = mode;
                NSLog(@"[TubeReplacerClassic] HLS: streaming playback mode (was %d)", mode);
                ((void (*)(id, SEL, int))objc_msgSend)(av, @selector(setPlaybackMode:), 1);
            } else if (!hls && gTRCSavedPlaybackMode >= 0 && mode != gTRCSavedPlaybackMode) {
                ((void (*)(id, SEL, int))objc_msgSend)(av, @selector(setPlaybackMode:), gTRCSavedPlaybackMode);
            }
        }
    } @catch (NSException *e) {}
    NSLog(@"[TubeReplacerClassic] player loads %@", path);
    %orig;
}
%end

%hook MPItem
- (id)initWithPath:(NSString *)path error:(NSError **)error {
    id item = %orig;
    @try {
        NSNumber *d = path ? TRCDurationFor(TRCDurationKey(path)) : nil;
        if (item && d && [item respondsToSelector:@selector(setOverrideDuration:)]) {
            ((void (*)(id, SEL, double))objc_msgSend)(item, @selector(setOverrideDuration:), [d doubleValue]);
            if ([item respondsToSelector:@selector(postDurationDidChange)]) [item performSelector:@selector(postDurationDidChange)];
            NSLog(@"[TubeReplacerClassic] HLS: length set to %@ s", d);
        }
    } @catch (NSException *e) {}
    return item;
}
%end

%hook MPAVController
- (void)setCurrentTime:(double)t options:(int)options {
    if (TRCHoldSeek(self, t, options)) return;
    %orig;
}
- (void)_itemFailedToPlayNotification:(NSNotification *)n {
    NSLog(@"[TubeReplacerClassic] player: item failed to play %@", [n userInfo]);
    %orig;
}
%end

// iPhone OS 3's player
%hook AVController
- (void)setCurrentTime:(double)t options:(int)options {
    if (TRCHoldSeek(self, t, options)) return;
    %orig;
}
%end

// the local server started early (a background thread) so the first video does not wait for it
@interface NSObject (TRCWarmUp)
+ (void)tr_warmUpLocalServer;
@end
@implementation NSObject (TRCWarmUp)
+ (void)tr_warmUpLocalServer {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    NSString *u = TRStreamRouteURL(@"warmup");
    NSLog(@"[TubeReplacerClassic] local server %@", u ? @"started" : @"did not start");
    [pool drain];
}
@end

static void TRCInstallStreamHelpers(void) {
    // the local route's stream lookup (the plain 360p file), and the answers the local HD stream may reuse
    TRSetStreamResolver(^NSDictionary *(NSString *vid) { return TRCPlain360(vid); });
    TRSetPlayerFinder(^NSDictionary *(NSString *vid) {
        for (YoutubeClientType *c in @[[YoutubeClientType visionOSClient], [YoutubeClientType androidVrClient], [YoutubeClientType iosClient]]) {
            NSDictionary *j = TRCSyncPlayerRequest(vid, c);
            if ([[TRJSONUtils arrayFromJSON:j keyPath:@"streamingData.adaptiveFormats"] count]) return j;
        }
        return nil;
    });
    [NSThread detachNewThreadSelector:@selector(tr_warmUpLocalServer) toTarget:[NSObject class] withObject:nil];
    TRCPinLocalConverterSettings();
}


#pragma mark - Account lists (subscriptions / playlists) served as Atom to the framework's own parser

static NSString *TRCXML(NSString *s) {
    if (!s) return @"";
    s = [s stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"];
    s = [s stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"];
    s = [s stringByReplacingOccurrencesOfString:@">" withString:@"&gt;"];
    s = [s stringByReplacingOccurrencesOfString:@"\"" withString:@"&quot;"];
    return [s stringByReplacingOccurrencesOfString:@"'" withString:@"&apos;"];
}

static NSDictionary *TRCSyncGET(NSString *url, NSString *token) {
    if (TRCUsesCookies()) return nil; // the Data API takes OAuth tokens only: the InnerTube fallbacks answer instead
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]
                                                     cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20.0];
    [r setValue:[NSString stringWithFormat:@"Bearer %@", token] forHTTPHeaderField:@"Authorization"];
    NSError *err = nil; NSInteger code = 0;
    NSData *d = TRCSend(r, NULL, &code, &err);
    id j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    NSLog(@"[TubeReplacerClassic] GET %@ -> %ld, %lu bytes err=%@", url, (long)code, (unsigned long)[d length], err);
    return [j isKindOfClass:[NSDictionary class]] && code < 400 ? j : nil;
}

static NSString *TRCThumb(NSDictionary *snippet) {
    NSDictionary *th = snippet[@"thumbnails"];
    return th[@"high"][@"url"] ?: th[@"medium"][@"url"] ?: th[@"default"][@"url"] ?: @"http://www.youtube.com/img/pic_youtubelogo_123x63.gif";
}

static NSString *TRCAtomHeader(NSString *kind, NSString *title, NSUInteger count) {
    return [NSString stringWithFormat:
        @"<?xml version='1.0' encoding='UTF-8'?><feed xmlns='http://www.w3.org/2005/Atom' xmlns:media='http://search.yahoo.com/mrss/' "
        @"xmlns:openSearch='http://a9.com/-/spec/opensearchrss/1.0/' xmlns:gd='http://schemas.google.com/g/2005' xmlns:yt='http://gdata.youtube.com/schemas/2007'>"
        @"<id>http://gdata.youtube.com/feeds/api/users/default/%@</id><updated>2014-01-01T00:00:00.000Z</updated>"
        @"<category scheme='http://schemas.google.com/g/2005#kind' term='http://gdata.youtube.com/schemas/2007#%@'/>"
        @"<title type='text'>%@</title><author><name>default</name><uri>http://gdata.youtube.com/feeds/api/users/default</uri></author>"
        @"<openSearch:totalResults>%lu</openSearch:totalResults><openSearch:startIndex>1</openSearch:startIndex><openSearch:itemsPerPage>%lu</openSearch:itemsPerPage>",
        kind, [kind isEqualToString:@"subscriptions"] ? @"subscription" : @"playlistLink", title, (unsigned long)count, (unsigned long)count];
}

// ---- InnerTube helpers shared by the account lists, My Videos and comments ----

static NSDictionary *TRCSyncJSONRequest(NSURLRequest *req, NSString *what) {
    if (!req) return nil;
    NSError *err = nil; NSInteger code = 0;
    NSData *d = TRCSend(req, NULL, &code, &err);
    id j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    NSLog(@"[TubeReplacerClassic] %@ -> %ld, %lu bytes err=%@", what, (long)code, (unsigned long)[d length], err);
    return [j isKindOfClass:[NSDictionary class]] && code < 400 ? j : nil;
}

static NSDictionary *TRCTVCall(NSString *endpoint, NSDictionary *body) {
    return TRCSyncJSONRequest(TRCMakeTVRequest(endpoint, body, nil), [@"tv " stringByAppendingString:endpoint]);
}

// simpleText / runs / content (view models) / plain string
static NSString *TRCText(id t) {
    if ([t isKindOfClass:[NSString class]]) return t;
    if (![t isKindOfClass:[NSDictionary class]]) return nil;
    if ([t[@"simpleText"] isKindOfClass:[NSString class]]) return t[@"simpleText"];
    if ([t[@"content"] isKindOfClass:[NSString class]]) return t[@"content"];
    if ([t[@"runs"] isKindOfClass:[NSArray class]]) {
        NSMutableString *m = [NSMutableString string];
        for (id r in t[@"runs"]) if ([r isKindOfClass:[NSDictionary class]] && [r[@"text"] isKindOfClass:[NSString class]]) [m appendString:r[@"text"]];
        return [m length] ? m : nil;
    }
    return nil;
}

// First text under one of `keys`, searched a few levels down.
static NSString *TRCFindTextKey(id node, NSArray *keys, int depth) {
    if (depth < 0) return nil;
    if ([node isKindOfClass:[NSArray class]]) {
        for (id v in node) { NSString *s = TRCFindTextKey(v, keys, depth - 1); if (s) return s; }
        return nil;
    }
    if (![node isKindOfClass:[NSDictionary class]]) return nil;
    for (NSString *k in keys) { NSString *s = TRCText(node[k]); if ([s length]) return s; }
    for (id v in [node allValues]) { NSString *s = TRCFindTextKey(v, keys, depth - 1); if (s) return s; }
    return nil;
}

// Largest thumbnail URL a few levels down (thumbnails[] or image view model sources[]).
static NSString *TRCFindThumb(id node, int depth) {
    if (depth < 0) return nil;
    if ([node isKindOfClass:[NSArray class]]) {
        for (id v in node) { NSString *s = TRCFindThumb(v, depth - 1); if (s) return s; }
        return nil;
    }
    if (![node isKindOfClass:[NSDictionary class]]) return nil;
    for (NSString *k in @[@"thumbnails", @"sources"]) {
        NSArray *a = node[k];
        if ([a isKindOfClass:[NSArray class]] && [a count]) {
            NSString *u = [[a lastObject] isKindOfClass:[NSDictionary class]] ? [a lastObject][@"url"] : nil;
            if ([u isKindOfClass:[NSString class]] && [u length]) return [u hasPrefix:@"//"] ? [@"https:" stringByAppendingString:u] : u;
        }
    }
    for (id v in [node allValues]) { NSString *s = TRCFindThumb(v, depth - 1); if (s) return s; }
    return nil;
}

static NSString *TRCEndpointBrowseId(NSDictionary *d) {
    for (NSString *k in @[@"navigationEndpoint", @"endpoint", @"onSelectCommand", @"serviceEndpoint", @"command", @"onTap"]) {
        id e = d[k];
        if (![e isKindOfClass:[NSDictionary class]]) continue;
        if ([e[@"innertubeCommand"] isKindOfClass:[NSDictionary class]]) e = e[@"innertubeCommand"];
        NSString *b = [e[@"browseEndpoint"] isKindOfClass:[NSDictionary class]] ? e[@"browseEndpoint"][@"browseId"] : nil;
        if ([b isKindOfClass:[NSString class]] && [b length]) return b;
    }
    return nil;
}

static BOOL TRCIsChannelId(id s) {
    return [s isKindOfClass:[NSString class]] && [s length] == 24 && [s hasPrefix:@"UC"];
}

// Subscribed channels out of any InnerTube layout (web channelRenderer, TV nav tabs, guide entries...).
static void TRCCollectChannels(id node, NSMutableArray *out, NSMutableSet *seen) {
    if ([node isKindOfClass:[NSArray class]]) { for (id v in node) TRCCollectChannels(v, out, seen); return; }
    if (![node isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *d = node;
    if (d[@"videoId"] || d[@"watchEndpoint"]) return; // a video and its owner link: not a subscription entry
    NSString *cid = TRCIsChannelId(d[@"channelId"]) ? d[@"channelId"] : nil;
    if (!cid) { NSString *b = TRCEndpointBrowseId(d); if (TRCIsChannelId(b)) cid = b; }
    if (cid) {
        NSString *title = TRCText(d[@"title"]) ?: TRCText(d[@"formattedTitle"]) ?: TRCFindTextKey(d, @[@"title"], 3);
        if ([title length] && ![seen containsObject:cid]) {
            [seen addObject:cid];
            [out addObject:@{ @"id": cid, @"title": title, @"thumb": TRCFindThumb(d, 5) ?: @"" }];
            return;
        }
    }
    for (id v in [d allValues]) TRCCollectChannels(v, out, seen);
}

// The account's playlists (web gridPlaylistRenderer / lockupViewModel, TV tiles...).
static void TRCCollectPlaylists(id node, NSMutableArray *out, NSMutableSet *seen) {
    if ([node isKindOfClass:[NSArray class]]) { for (id v in node) TRCCollectPlaylists(v, out, seen); return; }
    if (![node isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *d = node;
    NSString *pid = nil;
    if ([d[@"playlistId"] isKindOfClass:[NSString class]] && !d[@"videoId"] && (d[@"title"] || d[@"thumbnail"] || d[@"thumbnailRenderer"])) pid = d[@"playlistId"];
    else if ([d[@"contentType"] isEqual:@"LOCKUP_CONTENT_TYPE_PLAYLIST"] && [d[@"contentId"] isKindOfClass:[NSString class]]) pid = d[@"contentId"];
    else if ([d[@"contentType"] isEqual:@"TILE_CONTENT_TYPE_PLAYLIST"]) {
        NSString *b = TRCEndpointBrowseId(d);
        if ([b hasPrefix:@"VL"]) pid = [b substringFromIndex:2];
    }
    if (!pid) {
        NSString *b = TRCEndpointBrowseId(d);
        if ([b hasPrefix:@"VLPL"] && (d[@"title"] || d[@"formattedTitle"])) pid = [b substringFromIndex:2];
    }
    if ([pid length]) {
        if ([pid isEqualToString:@"WL"] || [pid isEqualToString:@"LL"] || [pid hasPrefix:@"RD"]) return; // own sections / mixes
        NSString *title = TRCText(d[@"title"]) ?: TRCText(d[@"formattedTitle"]) ?: TRCFindTextKey(d, @[@"title"], 4);
        if ([title length] && ![seen containsObject:pid]) {
            [seen addObject:pid];
            NSString *count = TRCFindTextKey(d, @[@"videoCountText", @"videoCountShortText", @"videoCount"], 6) ?: @"";
            if (![count length]) {
                NSString *badge = TRCFindTextKey(d, @[@"text"], 8);
                if ([badge rangeOfString:@"video"].location != NSNotFound) count = badge;
            }
            [out addObject:@{ @"id": pid, @"title": title, @"thumb": TRCFindThumb(d, 6) ?: @"", @"count": @(TRCParseCount(count)) }];
        }
        return;
    }
    for (id v in [d allValues]) TRCCollectPlaylists(v, out, seen);
}

static NSArray *TRCSubscribedChannels(NSString *token) {
    NSMutableArray *out = [NSMutableArray array];
    // 1. Data API v3
    NSDictionary *j = TRCSyncGET(@"https://www.googleapis.com/youtube/v3/subscriptions?part=snippet&mine=true&maxResults=50&order=alphabetical", token);
    for (NSDictionary *it in j[@"items"]) {
        NSDictionary *sn = it[@"snippet"];
        NSString *cid = sn[@"resourceId"][@"channelId"];
        if ([cid length]) [out addObject:@{ @"id": cid, @"title": sn[@"title"] ?: @"Untitled", @"thumb": TRCThumb(sn) }];
    }
    if ([out count]) return out;
    // 2. InnerTube: the web "All subscriptions" page, then the TV subscriptions page's channel column
    NSMutableSet *seen = [NSMutableSet set];
    NSDictionary *w = TRCTXCallTok(@"browse", @{ @"browseId": @"FEchannels" }, 1, token);
    TRCCollectChannels(w[@"contents"], out, seen);
    for (int page = 0; page < 6 && [out count]; page++) { // follow continuations for long lists
        NSString *c = TRCFindContinuation(w[@"onResponseReceivedActions"] ?: w[@"contents"]);
        if (![c length]) break;
        w = TRCTXCallTok(@"browse", @{ @"continuation": c }, 1, token);
        NSUInteger before = [out count];
        TRCCollectChannels(w[@"onResponseReceivedActions"], out, seen);
        if ([out count] == before) break;
    }
    if (![out count]) TRCCollectChannels(TRCTVCall(@"browse", @{ @"browseId": @"FEsubscriptions" })[@"contents"], out, seen);
    NSLog(@"[TubeReplacerClassic] subscriptions: %lu channels (InnerTube)", (unsigned long)[out count]);
    return out;
}

// The account's own playlist ids: those (possibly private) load through the signed-in TV client.
static NSMutableSet *gTRCMyPlaylists = nil;
static BOOL TRCIsPublicPlaylistGuess(NSString *pid) {
    @synchronized ([NSUserDefaults class]) { return ![gTRCMyPlaylists containsObject:pid]; }
}
static NSArray *TRCAccountPlaylistsImpl(NSString *token);
static NSArray *TRCAccountPlaylists(NSString *token) {
    NSArray *out = TRCAccountPlaylistsImpl(token);
    @synchronized ([NSUserDefaults class]) {
        if (!gTRCMyPlaylists) gTRCMyPlaylists = [[NSMutableSet alloc] init];
        for (NSDictionary *it in out) [gTRCMyPlaylists addObject:it[@"id"]];
    }
    return out;
}
static NSArray *TRCAccountPlaylistsImpl(NSString *token) {
    NSMutableArray *out = [NSMutableArray array];
    NSDictionary *j = TRCSyncGET(@"https://www.googleapis.com/youtube/v3/playlists?part=snippet,contentDetails&mine=true&maxResults=50", token);
    for (NSDictionary *it in j[@"items"]) {
        if (![it[@"id"] length]) continue;
        [out addObject:@{ @"id": it[@"id"], @"title": it[@"snippet"][@"title"] ?: @"Untitled", @"desc": it[@"snippet"][@"description"] ?: @"",
                          @"thumb": TRCThumb(it[@"snippet"]), @"count": it[@"contentDetails"][@"itemCount"] ?: @0 }];
    }
    if ([out count]) return out;
    NSMutableSet *seen = [NSMutableSet set];
    TRCCollectPlaylists(TRCTXCallTok(@"browse", @{ @"browseId": @"FEplaylist_aggregation" }, 1, token)[@"contents"], out, seen);
    if (![out count]) TRCCollectPlaylists(TRCTXCallTok(@"browse", @{ @"browseId": @"FElibrary" }, 1, token)[@"contents"], out, seen);
    if (![out count]) TRCCollectPlaylists(TRCTVCall(@"browse", @{ @"browseId": @"FEmy_youtube" })[@"contents"], out, seen);
    if (![out count]) TRCCollectPlaylists(TRCTVCall(@"browse", @{ @"browseId": @"FElibrary" })[@"contents"], out, seen);
    NSLog(@"[TubeReplacerClassic] playlists: %lu (InnerTube)", (unsigned long)[out count]);
    return out;
}

static NSString *TRCFindChannelIdString(id node, int depth) {
    if (depth < 0) return nil;
    if ([node isKindOfClass:[NSArray class]]) { for (id v in node) { NSString *s = TRCFindChannelIdString(v, depth - 1); if (s) return s; } return nil; }
    if (![node isKindOfClass:[NSDictionary class]]) return nil;
    for (NSString *k in @[@"channelId", @"browseId", @"externalChannelId"]) if (TRCIsChannelId(node[k])) return node[k];
    for (id v in [node allValues]) { NSString *s = TRCFindChannelIdString(v, depth - 1); if (s) return s; }
    return nil;
}

// The signed-in account's own channel id ("UC..."), cached.
static NSString *TRCMyChannelId(void) {
    static NSString *cached = nil;
    if (cached) return cached;
    NSString *token = TRCValidAccessToken();
    if (![token length]) return nil;
    NSString *cid = nil;
    NSDictionary *j = TRCSyncGET(@"https://www.googleapis.com/youtube/v3/channels?part=id&mine=true", token);
    if (TRCIsChannelId(j[@"items"][0][@"id"])) cid = j[@"items"][0][@"id"];
    if (!cid) cid = TRCFindChannelIdString(TRCTXCallTok(@"account/account_menu", @{}, 1, token)[@"actions"], 40);
    if (!cid) cid = TRCFindChannelIdString(TRCTVCall(@"account/accounts_list", @{}), 40);
    if (!cid) { // last resort: the "Your channel"/"Your videos" entries of the signed-in guide
        NSDictionary *g = TRCTXCallTok(@"guide", @{}, 1, token);
        cid = TRCFindChannelIdString(g[@"items"], 12);
    }
    NSLog(@"[TubeReplacerClassic] my channel id: %@", cid);
    if (cid) cached = [cid copy];
    return cached;
}

static NSData *TRCSubscriptionsAtom(NSString *token) {
    NSArray *items = TRCSubscribedChannels(token);
    NSMutableString *x = [NSMutableString stringWithString:TRCAtomHeader(@"subscriptions", @"Subscriptions", [items count])];
    for (NSDictionary *it in items) {
        NSString *cid = TRCXML(it[@"id"]);
        NSString *title = TRCXML(it[@"title"]);
        NSString *thumb = TRCXML([it[@"thumb"] length] ? it[@"thumb"] : @"http://www.youtube.com/img/pic_youtubelogo_123x63.gif");
        [x appendFormat:
            @"<entry><id>tag:youtube.com,2008:user:default:subscription:%@</id><published>2014-01-01T00:00:00.000Z</published><updated>2014-01-01T00:00:00.000Z</updated>"
            @"<category scheme='http://schemas.google.com/g/2005#kind' term='http://gdata.youtube.com/schemas/2007#subscription'/>"
            @"<category scheme='http://gdata.youtube.com/schemas/2007/subscriptiontypes.cat' term='channel'/>"
            @"<title type='text'>%@</title>"
            @"<content type='application/atom+xml' src='http://gdata.youtube.com/feeds/api/users/%@/uploads'/>"
            @"<link rel='self' type='application/atom+xml' href='http://gdata.youtube.com/feeds/api/users/default/subscriptions/%@'/>"
            @"<link rel='edit' type='application/atom+xml' href='http://gdata.youtube.com/feeds/api/users/default/subscriptions/%@'/>"
            @"<author><name>%@</name><uri>http://gdata.youtube.com/feeds/api/users/%@</uri></author>"
            @"<gd:feedLink rel='http://gdata.youtube.com/schemas/2007#user.uploads' href='http://gdata.youtube.com/feeds/api/users/%@/uploads'/>"
            @"<media:group><media:thumbnail url='%@' height='88' width='88' yt:name='default'/></media:group>"
            @"<yt:username>%@</yt:username><yt:subscriptionType>channel</yt:subscriptionType></entry>",
            cid, title, cid, cid, cid, title, cid, cid, thumb, title];
    }
    [x appendString:@"</feed>"];
    return [x dataUsingEncoding:NSUTF8StringEncoding];
}

static NSData *TRCPlaylistsAtom(NSString *token) {
    NSArray *items = TRCAccountPlaylists(token);
    NSMutableString *x = [NSMutableString stringWithString:TRCAtomHeader(@"playlists", @"Playlists", [items count])];
    for (NSDictionary *it in items) {
        NSString *pid = TRCXML(it[@"id"]);
        NSString *title = TRCXML(it[@"title"]);
        NSString *desc = TRCXML(it[@"desc"] ?: @"");
        NSString *thumb = TRCXML([it[@"thumb"] length] ? it[@"thumb"] : @"http://www.youtube.com/img/pic_youtubelogo_123x63.gif");
        [x appendFormat:
            @"<entry><id>http://gdata.youtube.com/feeds/api/users/default/playlists/%@</id><published>2014-01-01T00:00:00.000Z</published><updated>2014-01-01T00:00:00.000Z</updated>"
            @"<category scheme='http://schemas.google.com/g/2005#kind' term='http://gdata.youtube.com/schemas/2007#playlistLink'/>"
            @"<title type='text'>%@</title><content type='application/atom+xml' src='http://gdata.youtube.com/feeds/api/playlists/%@'/>"
            @"<link rel='alternate' type='text/html' href='http://gdata.youtube.com/feeds/api/playlists/%@'/>"
            @"<link rel='self' type='application/atom+xml' href='http://gdata.youtube.com/feeds/api/users/default/playlists/%@'/>"
            @"<link rel='edit' type='application/atom+xml' href='http://gdata.youtube.com/feeds/api/playlists/%@'/>"
            @"<author><name>%@</name><uri>http://gdata.youtube.com/feeds/api/users/default</uri></author>"
            @"<yt:description>%@</yt:description><summary>%@</summary>"
            @"<media:group><media:thumbnail url='%@' height='90' width='120' yt:name='default'/></media:group>"
            @"<yt:countHint>%@</yt:countHint><yt:playlistId>%@</yt:playlistId></entry>",
            pid, title, pid, pid, pid, pid, TRCXML(TRCAccountName()), desc, desc, thumb, it[@"count"] ?: @0, pid];
    }
    [x appendString:@"</feed>"];
    return [x dataUsingEncoding:NSUTF8StringEncoding];
}

// Feed the framework's own XML parser, exactly as the connection would have.
static void TRCServeAccountList(id request, NSURLRequest *urlRequest) {
    NSString *path = [[urlRequest URL] path] ?: @"";
    BOOL playlists = [path rangeOfString:@"playlists"].location != NSNotFound;
    id req = [request retain];
    NSLog(@"[TubeReplacerClassic] account list %@ for %@ (%@)", playlists ? @"playlists" : @"subscriptions", [request class],
          TRCUsesCookies() ? @"web sign-in" : (TRCSignedIn() ? @"code sign-in" : @"signed out"));
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSData *atom = nil;
        NSString *token = TRCValidAccessToken();
        if ([token length]) atom = playlists ? TRCPlaylistsAtom(token) : TRCSubscriptionsAtom(token);
        if (!atom) { // signed out or request refused: an empty (valid) feed
            NSString *empty = [NSString stringWithFormat:@"%@</feed>", TRCAtomHeader(playlists ? @"playlists" : @"subscriptions", playlists ? @"Playlists" : @"Subscriptions", 0)];
            atom = [empty dataUsingEncoding:NSUTF8StringEncoding];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            @try {
                int rc = ((int (*)(id, SEL, id))objc_msgSend)(req, @selector(parseData:), atom);
                NSLog(@"[TubeReplacerClassic] account list (%@) parsed rc=%d", playlists ? @"playlists" : @"subscriptions", rc);
                if (rc == 0) ((void (*)(id, SEL))objc_msgSend)(req, @selector(didParseData));
                else ((void (*)(id, SEL, id))objc_msgSend)(req, @selector(failWithError:), [NSError errorWithDomain:@"TubeReplacer" code:rc userInfo:nil]);
            } @catch (NSException *e) { NSLog(@"[TubeReplacerClassic] account list threw %@", e); }
            [req release];
        });
    });
}

#pragma mark - Comments (YTCommentsRequest) and posting a comment, through InnerTube

@interface TRRequestBuilder (TRCPrivate)
+ (NSString *)encodeCommentParams:(NSString *)videoId;
+ (NSString *)encodeCommentsContinuation:(NSString *)videoId sortBy:(NSString *)sortBy;
@end

static char kTRCCommentNextKey;   // continuation for "Load More Comments"
static char kTRCCommentCountKey;  // comments delivered so far
static char kTRCCommentTotalKey;  // total from the header
static NSMutableDictionary *gTRCCreateParams = nil; // videoId -> createCommentParams

static NSString *TRCCommentKey(const char *sym, NSString *fallback) {
    NSString **p = (NSString **)dlsym(RTLD_DEFAULT, sym);
    return (p && *p) ? *p : fallback;
}

static id TRCIvar(id obj, const char *name) {
    Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
    return iv ? object_getIvar(obj, iv) : nil;
}

static NSString *TRCFindStringKey(id node, NSString *key, int depth) {
    if (depth < 0) return nil;
    if ([node isKindOfClass:[NSArray class]]) { for (id v in node) { NSString *s = TRCFindStringKey(v, key, depth - 1); if (s) return s; } return nil; }
    if (![node isKindOfClass:[NSDictionary class]]) return nil;
    if ([node[key] isKindOfClass:[NSString class]] && [node[key] length]) return node[key];
    for (id v in [node allValues]) { NSString *s = TRCFindStringKey(v, key, depth - 1); if (s) return s; }
    return nil;
}

// The comments section's first continuation, out of a /next reply.
static NSString *TRCCommentsTokenFromNext(NSDictionary *j) {
    NSMutableArray *stack = [NSMutableArray arrayWithObject:j ?: @{}];
    while ([stack count]) {
        id n = [stack lastObject]; [stack removeLastObject];
        if ([n isKindOfClass:[NSArray class]]) { [stack addObjectsFromArray:n]; continue; }
        if (![n isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *isr = n[@"itemSectionRenderer"];
        if ([isr isKindOfClass:[NSDictionary class]] && [isr[@"sectionIdentifier"] isEqual:@"comment-item-section"]) {
            NSString *t = TRCFindContinuation(isr[@"contents"]);
            if (t) return t;
        }
        NSDictionary *ep = n[@"engagementPanelSectionListRenderer"];
        if ([ep isKindOfClass:[NSDictionary class]] && [[ep[@"panelIdentifier"] description] rangeOfString:@"comment"].location != NSNotFound) {
            NSString *t = TRCFindContinuation(ep[@"content"]);
            if (t) return t;
        }
        [stack addObjectsFromArray:[n allValues]];
    }
    return nil;
}

// Threads (top-level comments) in reply order, without descending into their replies; plus the next-page token.
static void TRCCollectThreads(id node, NSMutableArray *threads, NSString **next) {
    if ([node isKindOfClass:[NSArray class]]) { for (id v in node) TRCCollectThreads(v, threads, next); return; }
    if (![node isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *d = node;
    if ([d[@"commentThreadRenderer"] isKindOfClass:[NSDictionary class]]) { [threads addObject:d[@"commentThreadRenderer"]]; return; }
    if ([d[@"commentRenderer"] isKindOfClass:[NSDictionary class]]) { [threads addObject:@{ @"comment": d }]; return; }
    if ([d[@"continuationItemRenderer"] isKindOfClass:[NSDictionary class]]) {
        if (next && !*next) *next = TRCFindContinuation(d[@"continuationItemRenderer"]);
        return;
    }
    if ([d[@"commentsHeaderRenderer"] isKindOfClass:[NSDictionary class]]) return;
    for (id v in [d allValues]) TRCCollectThreads(v, threads, next);
}

static NSDictionary *TRCCommentEntities(NSDictionary *j) {
    NSMutableDictionary *map = [NSMutableDictionary dictionary];
    NSArray *muts = [TRJSONUtils arrayFromJSON:j keyPath:@"frameworkUpdates.entityBatchUpdate.mutations"];
    for (NSDictionary *m in muts) {
        if (![m isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *p = [m[@"payload"] isKindOfClass:[NSDictionary class]] ? m[@"payload"][@"commentEntityPayload"] : nil;
        if (![p isKindOfClass:[NSDictionary class]]) continue;
        if ([m[@"entityKey"] isKindOfClass:[NSString class]]) map[m[@"entityKey"]] = p;
        if ([p[@"key"] isKindOfClass:[NSString class]]) map[p[@"key"]] = p;
    }
    return map;
}

static NSDictionary *TRCCommentDict(NSString *author, NSString *text, NSString *when) {
    if (![text length]) return nil;
    if ([author hasPrefix:@"@"]) author = [author substringFromIndex:1];
    when = [when stringByReplacingOccurrencesOfString:@"(edited)" withString:@""];
    NSDate *date = [TRJSONUtils dateFromTimeAgo:[when stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]] ?: [NSDate date];
    return @{ TRCCommentKey("YTCommentAuthorKey", @"author"): author ?: @"",
              TRCCommentKey("YTCommentContentsKey", @"contents"): text,
              TRCCommentKey("YTCommentDateKey", @"date"): date };
}

// newer comment answers carry only the author's @handle: the channel's name from its RSS feed (or its page), kept in
// Caches/trchannelnames.plist
static NSString *TRCChannelNamesPath(void) {
    NSArray *c = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    return [c count] ? [c[0] stringByAppendingPathComponent:@"trchannelnames.plist"] : nil;
}
static NSMutableDictionary *TRCChannelNames(void) {
    static NSMutableDictionary *d = nil;
    @synchronized ([NSValue class]) {
        if (!d) { NSDictionary *f = TRCChannelNamesPath() ? [NSDictionary dictionaryWithContentsOfFile:TRCChannelNamesPath()] : nil; d = [[NSMutableDictionary alloc] initWithDictionary:f ?: @{}]; }
    }
    return d;
}
static NSString *TRCChannelName(NSString *cid, BOOL fetch) {
    if (![cid hasPrefix:@"UC"]) return nil;
    @synchronized ([NSValue class]) { NSString *n = TRCChannelNames()[cid]; if (n) return [[n retain] autorelease]; }
    if (!fetch || [NSThread isMainThread]) return nil;
    NSString *name = nil;
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"https://www.youtube.com/feeds/videos.xml?channel_id=%@", cid]]
                                                     cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:6.0];
    NSInteger code = 0;
    NSData *d = TRCSend(r, NULL, &code, NULL);
    NSString *x = (d && code == 200) ? [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] autorelease] : nil;
    NSRange a = x ? [x rangeOfString:@"<author>"] : NSMakeRange(NSNotFound, 0);
    if (a.location != NSNotFound) {
        NSRange n1 = [x rangeOfString:@"<name>" options:0 range:NSMakeRange(a.location, [x length] - a.location)];
        NSRange n2 = n1.location != NSNotFound ? [x rangeOfString:@"</name>" options:0 range:NSMakeRange(NSMaxRange(n1), [x length] - NSMaxRange(n1))] : n1;
        if (n2.location != NSNotFound) {
            name = [x substringWithRange:NSMakeRange(NSMaxRange(n1), n2.location - NSMaxRange(n1))];
            for (NSArray *e in @[ @[@"&amp;", @"&"], @[@"&lt;", @"<"], @[@"&gt;", @">"], @[@"&quot;", @"\""], @[@"&#39;", @"'"] ]) name = [name stringByReplacingOccurrencesOfString:e[0] withString:e[1]];
        }
    }
    if (![name length]) {
        // no feed: the channel page's title
        NSMutableURLRequest *b = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/browse?prettyPrint=false"] cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:6.0];
        [b setHTTPMethod:@"POST"];
        [b setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        [b setHTTPBody:[NSJSONSerialization dataWithJSONObject:@{ @"context": @{ @"client": @{ @"clientName": @"WEB", @"clientVersion": @"2.20250312.04.00", @"hl": @"en", @"gl": @"US" } }, @"browseId": cid } options:0 error:nil]];
        NSData *bd = TRCSend(b, NULL, NULL, NULL);
        id j = bd ? [NSJSONSerialization JSONObjectWithData:bd options:0 error:nil] : nil;
        NSString *t = [TRJSONUtils stringFromJSON:j keyPath:@"metadata.channelMetadataRenderer.title"] ?: [TRJSONUtils stringFromJSON:j keyPath:@"header.pageHeaderRenderer.pageTitle"];
        if ([t length]) name = t;
    }
    if ([name length]) @synchronized ([NSValue class]) {
        if ([TRCChannelNames() count] > 3000) [TRCChannelNames() removeAllObjects];
        TRCChannelNames()[cid] = name;
        if (TRCChannelNamesPath()) [TRCChannelNames() writeToFile:TRCChannelNamesPath() atomically:YES];
    }
    return name;
}

// One page of comments: { comments, next, total }.
static NSDictionary *TRCFetchComments(NSString *vid, NSString *token) {
    if (![token length]) {
        NSDictionary *n = TRCTXCall(@"next", @{ @"videoId": vid, @"contentCheckOk": @YES, @"racyCheckOk": @YES }, 1);
        token = TRCCommentsTokenFromNext(n);
        NSString *cp = TRCFindStringKey(n, @"createCommentParams", 60);
        if ([cp length]) @synchronized ([NSUserDefaults class]) { if (!gTRCCreateParams) gTRCCreateParams = [[NSMutableDictionary alloc] init]; gTRCCreateParams[vid] = cp; }
        if (![token length]) token = [TRRequestBuilder encodeCommentsContinuation:vid sortBy:@"top"];
    }
    NSDictionary *j = TRCTXCall(@"next", @{ @"continuation": token }, 1);
    if (!j) return nil;

    NSMutableArray *threads = [NSMutableArray array];
    NSString *next = nil;
    TRCCollectThreads(j[@"onResponseReceivedEndpoints"] ?: j[@"continuationContents"] ?: j, threads, &next);
    NSDictionary *ents = TRCCommentEntities(j);
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *t in threads) {
        NSDictionary *c = nil;
        NSString *key = [TRJSONUtils stringFromJSON:t keyPath:@"commentViewModel.commentViewModel.commentKey"];
        NSDictionary *p = key ? ents[key] : nil;
        if (p) {
            NSString *an = [TRJSONUtils stringFromJSON:p keyPath:@"author.displayName"];
            if (![an length] || [an hasPrefix:@"@"]) { NSString *cn = TRCChannelName([TRJSONUtils stringFromJSON:p keyPath:@"author.channelId"], YES); if ([cn length]) an = cn; }
            c = TRCCommentDict(an,
                               [TRJSONUtils stringFromJSON:p keyPath:@"properties.content.content"],
                               [TRJSONUtils stringFromJSON:p keyPath:@"properties.publishedTime"]);
        } else {
            NSDictionary *r = [TRJSONUtils dictFromJSON:t keyPath:@"comment.commentRenderer"];
            if (r) c = TRCCommentDict(TRCText(r[@"authorText"]), TRCText(r[@"contentText"]), TRCText(r[@"publishedTimeText"]));
        }
        if (c) [out addObject:c];
    }
    NSString *cp = TRCFindStringKey(j, @"createCommentParams", 60);
    if ([cp length]) @synchronized ([NSUserDefaults class]) { if (!gTRCCreateParams) gTRCCreateParams = [[NSMutableDictionary alloc] init]; gTRCCreateParams[vid] = cp; }
    unsigned int total = TRCParseCount(TRCFindTextKey(j, @[@"countText", @"commentsCount"], 30));
    NSLog(@"[TubeReplacerClassic] comments %@: %lu (threads %lu) total=%u next=%@", vid, (unsigned long)[out count], (unsigned long)[threads count], total, next ? @"yes" : @"no");
    return @{ @"comments": out, @"next": next ?: @"", @"total": @(total) };
}

static void TRCServeComments(id request, BOOL more) {
    id video = TRCIvar(request, "_video");
    NSString *vid = [video respondsToSelector:@selector(shortID)] ? [video performSelector:@selector(shortID)] : nil;
    if (![vid length] && [video respondsToSelector:@selector(ID)]) vid = [video performSelector:@selector(ID)];
    NSString *token = more ? objc_getAssociatedObject(request, &kTRCCommentNextKey) : nil;
    if (!more) {
        objc_setAssociatedObject(request, &kTRCCommentCountKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(request, &kTRCCommentTotalKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    id req = [request retain];
    NSString *v = [vid copy];
    NSLog(@"[TubeReplacerClassic] comments requested for %@ (more=%d)", vid, more);
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *page = nil;
        @try { if ([v length] && (!more || [token length])) page = TRCFetchComments(v, token); }
        @catch (NSException *e) { NSLog(@"[TubeReplacerClassic] comments threw %@", e); }
        dispatch_async(dispatch_get_main_queue(), ^{
            id delegate = TRCIvar(req, "_delegate");
            NSArray *comments = page[@"comments"] ?: @[];
            NSString *next = page[@"next"];
            unsigned int so_far = [objc_getAssociatedObject(req, &kTRCCommentCountKey) unsignedIntValue] + (unsigned int)[comments count];
            unsigned int total = [page[@"total"] unsignedIntValue];
            if (total) objc_setAssociatedObject(req, &kTRCCommentTotalKey, @(total), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            else total = [objc_getAssociatedObject(req, &kTRCCommentTotalKey) unsignedIntValue];
            objc_setAssociatedObject(req, &kTRCCommentCountKey, @(so_far), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(req, &kTRCCommentNextKey, [next length] ? next : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            unsigned int remaining = 0;
            if ([next length]) remaining = total > so_far ? total - so_far : 25;
            @try {
                NSMutableArray *store = TRCIvar(req, "_comments");
                if ([store isKindOfClass:[NSMutableArray class]]) [store addObjectsFromArray:comments];
                SEL ok = NSSelectorFromString(@"commentsRequest:receivedComments:commentsRemaining:");
                SEL bad = NSSelectorFromString(@"commentsRequest:didFailWithError:");
                if (!page && [delegate respondsToSelector:bad])
                    ((void (*)(id, SEL, id, id))objc_msgSend)(delegate, bad, req, [NSError errorWithDomain:@"TubeReplacer" code:1 userInfo:@{ NSLocalizedDescriptionKey: @"Comments could not be loaded." }]);
                else if ([delegate respondsToSelector:ok])
                    ((void (*)(id, SEL, id, id, unsigned int))objc_msgSend)(delegate, ok, req, comments, remaining);
            } @catch (NSException *e) { NSLog(@"[TubeReplacerClassic] comments delivery threw %@", e); }
            [req release];
        });
    });
    [v release];
}

%hook YTCommentsRequest

- (void)_requestCommentsFromURL:(id)url {
    TRCServeComments(self, NO);
}

- (void)requestMoreComments {
    TRCServeComments(self, YES);
}

%end

// ---- posting: let the framework set the post up (type, delegate), but send it through InnerTube ----
static char kTRCOwnPostKey;

static NSError *TRCCreateComment(NSString *vid, NSString *text) {
    NSString *token = TRCValidAccessToken();
    if (![token length]) return [NSError errorWithDomain:@"TubeReplacer" code:401 userInfo:@{ NSLocalizedDescriptionKey: @"Sign in to post comments." }];
    NSString *params = nil;
    @synchronized ([NSUserDefaults class]) { params = [[gTRCCreateParams[vid] retain] autorelease]; }
    if (![params length]) params = [TRRequestBuilder encodeCommentParams:vid];
    NSDictionary *body = @{ @"createCommentParams": params ?: @"", @"commentText": text ?: @"" };
    NSDictionary *j = TRCTXCallTok(@"comment/create_comment", body, 1, token);
    BOOL ok = j && !j[@"error"] && (j[@"actions"] || [[TRJSONUtils stringFromJSON:j keyPath:@"actionResult.status"] isEqualToString:@"STATUS_SUCCEEDED"]);
    if (!ok) {
        NSLog(@"[TubeReplacerClassic] create_comment (web) failed: %@", j[@"error"] ?: j);
        j = TRCTVCall(@"comment/create_comment", body);
        ok = j && !j[@"error"] && (j[@"actions"] || [[TRJSONUtils stringFromJSON:j keyPath:@"actionResult.status"] isEqualToString:@"STATUS_SUCCEEDED"]);
        if (!ok) NSLog(@"[TubeReplacerClassic] create_comment (tv) failed: %@", j[@"error"] ?: j);
    }
    NSLog(@"[TubeReplacerClassic] create_comment %@ -> %d", vid, ok);
    return ok ? nil : [NSError errorWithDomain:@"TubeReplacer" code:2 userInfo:@{ NSLocalizedDescriptionKey: @"Your comment could not be posted." }];
}

%hook YTAuthenticatedAccountPost

- (void)postComment:(id)comment forVideo:(id)video {
    objc_setAssociatedObject(self, &kTRCOwnPostKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    @try { %orig; } @catch (NSException *e) { NSLog(@"[TubeReplacerClassic] postComment orig threw %@", e); }
    @try { ((void (*)(id, SEL, BOOL))objc_msgSend)(self, @selector(_listenForAuthenticationNotifications:), NO); } @catch (NSException *e) {}
    NSURLConnection *conn = TRCIvar(self, "_connection");
    if (conn) [conn cancel];
    NSString *vid = [video respondsToSelector:@selector(shortID)] ? [video performSelector:@selector(shortID)] : nil;
    if (![vid length] && [video respondsToSelector:@selector(ID)]) vid = [video performSelector:@selector(ID)];
    NSString *text = [comment description];
    id me = [self retain];
    NSString *v = [vid copy], *t = [text copy];
    NSLog(@"[TubeReplacerClassic] posting a comment on %@ (%lu chars)", vid, (unsigned long)[text length]);
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSError *err = [v length] ? TRCCreateComment(v, t) : [NSError errorWithDomain:@"TubeReplacer" code:3 userInfo:nil];
        [err retain];
        dispatch_async(dispatch_get_main_queue(), ^{
            Ivar ti = class_getInstanceVariable(object_getClass(me), "_type");
            int type = ti ? *(int *)((char *)me + ivar_getOffset(ti)) : 0;
            id delegate = TRCIvar(me, "_delegate");
            SEL done = NSSelectorFromString(@"YTAuthenticatedAccountPost:didFinishWithType:error:");
            @try {
                if ([delegate respondsToSelector:done]) ((void (*)(id, SEL, id, int, id))objc_msgSend)(delegate, done, me, type, err);
            } @catch (NSException *e) { NSLog(@"[TubeReplacerClassic] post delivery threw %@", e); }
            [err release]; [me release];
        });
        [v release]; [t release];
    });
}

// The framework's own (GData) send of a post we took over: drop it.
- (void)submitRequest {
    if (objc_getAssociatedObject(self, &kTRCOwnPostKey)) { NSLog(@"[TubeReplacerClassic] GData post suppressed"); return; }
    %orig;
}
- (void)connection:(id)c didReceiveResponse:(id)r { if (!objc_getAssociatedObject(self, &kTRCOwnPostKey)) %orig; }
- (void)connection:(id)c didReceiveData:(id)d { if (!objc_getAssociatedObject(self, &kTRCOwnPostKey)) %orig; }
- (void)connection:(id)c didFailWithError:(id)e { if (!objc_getAssociatedObject(self, &kTRCOwnPostKey)) %orig; }
- (void)connectionDidFinishLoading:(id)c { if (!objc_getAssociatedObject(self, &kTRCOwnPostKey)) %orig; }
- (void)_didAuthenticate:(id)n { if (!objc_getAssociatedObject(self, &kTRCOwnPostKey)) %orig; }
- (void)_failedToAuthenticate:(id)n { if (!objc_getAssociatedObject(self, &kTRCOwnPostKey)) %orig; }

%end

#pragma mark - Skip the (dead) device-auth deferral

// YTXMLHTTPRequest -loadRequest: parks the request until device/account
// authentication finishes. None of that can work any more, so go straight to the
// base class implementation that actually opens the connection.
%hook YTXMLHTTPRequest

- (void)loadRequest:(NSURLRequest *)request {
    NSLog(@"[TubeReplacerClassic] loadRequest: %@", [request URL]);
    if ([self isKindOfClass:NSClassFromString(@"YTCommentsRequest")]) { // a path that skipped _requestCommentsFromURL:
        TRCServeComments(self, NO);
        return;
    }
    NSString *upath = [[request URL] path] ?: @"";
    if ([self isKindOfClass:NSClassFromString(@"YTSubscriptionsRequest")] ||
        // the account's own lists asked for through another request class (the Playlists tab on some builds)
        ([upath rangeOfString:@"/users/default/"].location != NSNotFound &&
         ([upath hasSuffix:@"/subscriptions"] || [upath hasSuffix:@"/playlists"]))) {
        TRCServeAccountList(self, request);
        return;
    }
    struct objc_super sup;
    sup.receiver = self;
    sup.super_class = NSClassFromString(@"XMLSAXHTTPRequest");
    ((void (*)(struct objc_super *, SEL, id))objc_msgSendSuper)(&sup, @selector(loadRequest:), request);
}

%end

#pragma mark - Delegate plumbing

static void TRCDeliver(id request, id delegate, NSArray *videos, unsigned int start, unsigned int remaining) {
    SEL sel = NSSelectorFromString(@"searchRequest:receivedVideos:startIndex:videosRemaining:");
    if (![delegate respondsToSelector:sel]) return;
    ((void (*)(id, SEL, id, id, unsigned int, unsigned int))objc_msgSend)(delegate, sel, request, videos, start, remaining);
}

// Fallback loader: the framework's own connection never answered on some devices (no trust challenge, no response, no error).
// This one runs its own NSURLConnection with a server-trust bypass and hands the body to the same parser.
static char kTRCGotResponseKey;
@interface TRCDirectLoader : NSObject {
    NSMutableData *_data; NSURLConnection *_conn; id _request; id _delegate; unsigned int _start;
}
- (id)initWithRequest:(NSURLRequest *)req owner:(id)owner delegate:(id)delegate start:(unsigned int)start;
@end
@implementation TRCDirectLoader
- (id)initWithRequest:(NSURLRequest *)req owner:(id)owner delegate:(id)delegate start:(unsigned int)start {
    if ((self = [super init])) {
        _data = [[NSMutableData alloc] init]; _request = [owner retain]; _delegate = [delegate retain]; _start = start;
        _conn = [[NSURLConnection alloc] initWithRequest:req delegate:self startImmediately:NO];
        [_conn scheduleInRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
        [_conn start];
    }
    return self;
}
- (BOOL)connection:(NSURLConnection *)c canAuthenticateAgainstProtectionSpace:(NSURLProtectionSpace *)ps {
    return [[ps authenticationMethod] isEqualToString:NSURLAuthenticationMethodServerTrust];
}
- (void)connection:(NSURLConnection *)c didReceiveAuthenticationChallenge:(NSURLAuthenticationChallenge *)ch {
    NSURLProtectionSpace *ps = [ch protectionSpace];
    if ([ps serverTrust]) [[ch sender] useCredential:[NSURLCredential credentialForTrust:[ps serverTrust]] forAuthenticationChallenge:ch];
    else [[ch sender] continueWithoutCredentialForAuthenticationChallenge:ch];
}
- (void)connection:(NSURLConnection *)c didReceiveResponse:(NSURLResponse *)r {
    NSLog(@"[TubeReplacerClassic] direct: HTTP %ld", (long)([r isKindOfClass:[NSHTTPURLResponse class]] ? [(NSHTTPURLResponse *)r statusCode] : -1));
}
- (void)connection:(NSURLConnection *)c didReceiveData:(NSData *)d { [_data appendData:d]; }
- (void)connection:(NSURLConnection *)c didFailWithError:(NSError *)e {
    NSLog(@"[TubeReplacerClassic] direct: failed %@", e);
    TRCDeliver(_request, _delegate, @[], _start, 0);
    [self finish];
}
- (void)connectionDidFinishLoading:(NSURLConnection *)c {
    NSLog(@"[TubeReplacerClassic] direct: %lu bytes", (unsigned long)[_data length]);
    NSArray *videos = @[]; unsigned int remaining = 0;
    @try {
        int rc = ((int (*)(id, SEL, id))objc_msgSend)(_request, NSSelectorFromString(@"parseData:"), _data);
        if (rc == 0) {
            NSArray *v = [_request valueForKey:@"_videos"];
            if ([v isKindOfClass:[NSArray class]]) videos = [[v copy] autorelease];
            unsigned int total = [[_request valueForKey:@"_totalResults"] unsignedIntValue];
            unsigned int base = _start > 0 ? _start - 1 : 0;
            remaining = total > base + [videos count] ? total - base - (unsigned int)[videos count] : 0;
        }
    } @catch (NSException *e) { NSLog(@"[TubeReplacerClassic] direct: parse threw %@", e); }
    TRCDeliver(_request, _delegate, videos, _start, remaining);
    [self finish];
}
- (void)finish { [_conn release]; _conn = nil; [_request release]; _request = nil; [_delegate release]; _delegate = nil; [self release]; }
- (void)dealloc { [_data release]; [super dealloc]; }
@end

@interface YTSearchRequest (TRClassic)
- (void)tr_loadKind:(NSString *)kind key:(NSString *)key endpoint:(NSString *)endpoint body:(NSData *)body
             client:(YoutubeClientType *)client noauth:(BOOL)noauth startIndex:(unsigned int)start delegate:(id)delegate;
- (void)tr_startRequest:(NSMutableURLRequest *)req kind:(NSString *)kind key:(NSString *)key start:(unsigned int)start delegate:(id)delegate;
- (void)tr_loadTVBrowseId:(NSString *)browseId params:(NSString *)params key:(NSString *)key start:(unsigned int)start delegate:(id)delegate;
- (void)tr_deliverEmptyWithStart:(unsigned int)start delegate:(id)delegate;
- (void)tr_loadMyVideosStart:(unsigned int)start delegate:(id)delegate;
- (void)tr_loadWebBrowseId:(NSString *)browseId params:(NSString *)params key:(NSString *)key start:(unsigned int)start delegate:(id)delegate;
- (void)tr_standardFeedOfType:(NSString *)type start:(unsigned int)start delegate:(id)delegate;
- (void)tr_searchQuery:(NSString *)query key:(NSString *)key sortBy:(int)sortBy posted:(int)posted start:(unsigned int)start delegate:(id)delegate;
- (void)tr_standardFeedOfType:(NSString *)type timeQualifier:(NSString *)tq start:(unsigned int)start delegate:(id)delegate;
@end

%hook YTSearchRequest

%new
- (void)tr_deliverEmptyWithStart:(unsigned int)start delegate:(id)delegate {
    NSLog(@"[TubeReplacerClassic] unsupported/account feed -> empty list");
    id me = [self retain];
    id del = [delegate retain];
    dispatch_async(dispatch_get_main_queue(), ^{
        TRCDeliver(me, del, @[], start, 0);
        [me release];
        [del release];
    });
}

%new
- (void)tr_startRequest:(NSMutableURLRequest *)req kind:(NSString *)kind key:(NSString *)key start:(unsigned int)start delegate:(id)delegate {
    NSDictionary *info = @{ @"kind": kind, @"key": key, @"start": @(start) };
    NSLog(@"[TubeReplacerClassic] request kind=%@ key=%@ start=%u", kind, key, start);
    objc_setAssociatedObject(self, &kTRCInfoKey, info, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [req setTimeoutInterval:25]; // a stalled handshake must end in an error, not an endless spinner
    NSLog(@"[TubeReplacerClassic] -> %@", [req URL]);
    objc_setAssociatedObject(self, &kTRCGotResponseKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self loadRequest:req withDelegate:delegate accountAuthRequired:NO];
    id me = [self retain]; id del = [delegate retain]; NSURLRequest *rq = [req copy];
    // iOS 4's YouTube framework never answers these requests itself: load them directly straight away there
    int64_t wait = [[[UIDevice currentDevice] systemVersion] floatValue] < 5.0 ? (int64_t)(0.3 * NSEC_PER_SEC) : 10 * NSEC_PER_SEC;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, wait), dispatch_get_main_queue(), ^{
        if (!objc_getAssociatedObject(me, &kTRCGotResponseKey)) {
            NSLog(@"[TubeReplacerClassic] no answer from the framework's connection: loading %@ directly", [rq URL]);
            [[TRCDirectLoader alloc] initWithRequest:rq owner:me delegate:del start:start]; // releases itself
        }
        [me release]; [del release]; [rq release];
    });
}

%new
- (void)tr_loadKind:(NSString *)kind key:(NSString *)key endpoint:(NSString *)endpoint body:(NSData *)body
             client:(YoutubeClientType *)client noauth:(BOOL)noauth startIndex:(unsigned int)start delegate:(id)delegate {
    NSData *actualBody = body;
    if (start > 1 && ![kind isEqualToString:@"video"]) {
        NSString *token = nil;
        @synchronized (TRCTokens()) { token = TRCTokens()[key]; }
        if (!token) { [self tr_deliverEmptyWithStart:start delegate:delegate]; return; }
        actualBody = [TRRequestBuilder continueWithContext:token client:client];
    }
    [self tr_startRequest:TRCMakeRequest(endpoint, actualBody, client, noauth) kind:kind key:key start:start delegate:delegate];
}

// Authenticated browse (liked videos, watch later, subscriptions, ...) via the TV client.
%new
- (void)tr_loadTVBrowseId:(NSString *)browseId params:(NSString *)params key:(NSString *)key start:(unsigned int)start delegate:(id)delegate {
    if (!TRCSignedIn()) {
        NSLog(@"[TubeReplacerClassic] %@ needs sign-in -> empty list", key);
        [self tr_deliverEmptyWithStart:start delegate:delegate];
        return;
    }
    NSMutableURLRequest *req = nil;
    if (start > 1) {
        NSString *token = nil;
        @synchronized (TRCTokens()) { token = TRCTokens()[key]; }
        if (!token) { [self tr_deliverEmptyWithStart:start delegate:delegate]; return; }
        req = TRCMakeTVRequest(@"browse", @{ @"continuation": token }, nil);
    } else {
        req = TRCMakeTVRequest(@"browse", @{ @"browseId": browseId }, params);
    }
    if (!req) { [self tr_deliverEmptyWithStart:start delegate:delegate]; return; }
    [self tr_startRequest:req kind:@"list" key:key start:start delegate:delegate];
}

// Public browse (channel uploads, playlists) with the desktop client.
%new
- (void)tr_loadWebBrowseId:(NSString *)browseId params:(NSString *)params key:(NSString *)key start:(unsigned int)start delegate:(id)delegate {
    YoutubeClientType *c = [YoutubeClientType webClient];
    NSData *body = [TRRequestBuilder browseBodyWithId:browseId params:params client:c];
    [self tr_loadKind:@"list" key:key endpoint:@"browse" body:body client:c noauth:NO startIndex:start delegate:delegate];
}

// "My Videos": the signed-in account's uploads playlist.
%new
- (void)tr_loadMyVideosStart:(unsigned int)start delegate:(id)delegate {
    if (!TRCSignedIn()) { [self tr_deliverEmptyWithStart:start delegate:delegate]; return; }
    id me = [self retain]; id del = [delegate retain];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSString *cid = TRCMyChannelId();
        dispatch_async(dispatch_get_main_queue(), ^{
            // the channel's Videos tab: the same (working) path as any other channel's uploads
            if ([cid length]) [me tr_loadWebBrowseId:cid params:@"EgZ2aWRlb3PyBgQKAjoA" key:@"acct:uploads" start:start delegate:del];
            else [me tr_deliverEmptyWithStart:start delegate:del];
            [me release]; [del release];
        });
    });
}

%new
- (void)tr_searchQuery:(NSString *)query key:(NSString *)key sortBy:(int)sortBy posted:(int)posted start:(unsigned int)start delegate:(id)delegate {
    YoutubeClientType *c = [YoutubeClientType webMobileClient];
    NSData *body = [TRRequestBuilder searchBodyWithQuery:query type:1 sortBy:sortBy duration:0 hasCC:NO posted:posted client:c];
    [self tr_loadKind:@"list" key:key endpoint:@"search" body:body client:c noauth:NO startIndex:start delegate:delegate];
}

// GData standardfeeds/<type>?time=<qualifier> -> InnerTube.
%new
- (void)tr_standardFeedOfType:(NSString *)type timeQualifier:(NSString *)tq start:(unsigned int)start delegate:(id)delegate {
    NSString *t = [type lowercaseString];
    NSString *q = [tq lowercaseString];
    int posted = 0; // all_time
    if ([q rangeOfString:@"today"].location != NSNotFound) posted = 2;
    else if ([q rangeOfString:@"week"].location != NSNotFound) posted = 3;
    else if ([q rangeOfString:@"month"].location != NSNotFound) posted = 4;

    // A broad query is needed to sort the whole catalogue (override with ClassicFeedQuery).
    NSString *query = TRCPrefs()[@"ClassicFeedQuery"];
    if (![query length]) query = @"the";

    if ([t hasPrefix:@"most_recent"] || [t hasPrefix:@"recently_added"] || [t isEqualToString:@"recent"]) {
        [self tr_searchQuery:query key:@"feed:recent" sortBy:2 posted:0 start:start delegate:delegate];
    } else if ([t hasPrefix:@"most_viewed"] || [t hasPrefix:@"most_popular"]) {
        [self tr_searchQuery:query key:[NSString stringWithFormat:@"feed:viewed:%d", posted] sortBy:3 posted:posted start:start delegate:delegate];
    } else if ([t hasPrefix:@"top_rated"] || [t hasPrefix:@"top_favorites"]) {
        [self tr_searchQuery:query key:[NSString stringWithFormat:@"feed:rated:%d", posted] sortBy:1 posted:posted start:start delegate:delegate];
    } else {
        // Featured and anything else: the curated "trending" playlist (same default as the Google app).
        NSString *browseId = TRCPrefs()[@"TrendingBrowseId"];
        if (![browseId length]) {
            // The old curated playlist is gone; "featured" = most viewed this week.
            [self tr_searchQuery:query key:@"feed:featured" sortBy:3 posted:3 start:start delegate:delegate];
            return;
        }
        YoutubeClientType *c = [YoutubeClientType webMobileClient];
        NSData *body = [TRRequestBuilder browseBodyWithId:browseId params:nil client:c];
        [self tr_loadKind:@"list" key:@"feed:trending" endpoint:@"browse" body:body client:c noauth:NO startIndex:start delegate:delegate];
    }
}

%new
- (void)tr_standardFeedOfType:(NSString *)type start:(unsigned int)start delegate:(id)delegate {
    [self tr_standardFeedOfType:type timeQualifier:nil start:start delegate:delegate];
}

- (void)searchForVideosMatchingString:(NSString *)q startingAtIndex:(unsigned int)start maxResults:(unsigned int)max withDelegate:(id)delegate {
    [self tr_searchQuery:q ?: @"" key:[@"q:" stringByAppendingString:q ?: @""] sortBy:0 posted:0 start:start delegate:delegate];
}

- (void)searchForVideosByAuthor:(NSString *)author startingAtIndex:(unsigned int)start maxResults:(unsigned int)max withDelegate:(id)delegate {
    [self tr_searchQuery:author ?: @"" key:[@"a:" stringByAppendingString:author ?: @""] sortBy:0 posted:0 start:start delegate:delegate];
}

- (void)searchForStandardFeedVideosOfType:(NSString *)type startIndex:(unsigned int)start maxResults:(unsigned int)max timeQualifier:(id)tq withDelegate:(id)delegate {
    NSLog(@"[TubeReplacerClassic] standard feed type=%@ time=%@ start=%u", type, tq, start);
    [self tr_standardFeedOfType:type timeQualifier:[tq description] start:start delegate:delegate];
}

- (void)searchForVideoWithID:(NSString *)videoID withDelegate:(id)delegate {
    YoutubeClientType *c = [YoutubeClientType androidVrClient];
    NSData *body = [TRRequestBuilder playerBodyWithVideoId:videoID poToken:nil signatureTimestamp:nil client:c];
    [self tr_loadKind:@"video" key:[@"v:" stringByAppendingString:videoID ?: @""] endpoint:@"player" body:body
               client:c noauth:YES startIndex:1 delegate:delegate];
}

- (void)searchForVideosRelatedToVideo:(id)video startingAtIndex:(unsigned int)start maxResults:(unsigned int)max withDelegate:(id)delegate {
    NSString *vid = [video respondsToSelector:@selector(ID)] ? [video ID] : nil;
    if (![vid length]) { [self tr_deliverEmptyWithStart:start delegate:delegate]; return; }
    YoutubeClientType *c = [YoutubeClientType webMobileClient];
    NSData *body = [TRRequestBuilder nextBodyWithVideoId:vid client:c];
    [self tr_loadKind:@"list" key:[@"r:" stringByAppendingString:vid] endpoint:@"next" body:body
               client:c noauth:NO startIndex:start delegate:delegate];
}

// The generic entry point; other feed types funnel through here.
- (void)searchForVideosWithFeedURLBase:(id)base startingAtIndex:(unsigned int)start maxResults:(unsigned int)max
                     withTimeQualifier:(id)tq withFormatFilter:(BOOL)ff authenticationRequired:(BOOL)auth withDelegate:(id)delegate {
    NSString *s = [[base description] lowercaseString];
    NSLog(@"[TubeReplacerClassic] feed url=%@ time=%@ auth=%d start=%u", s, tq, auth, start);
    NSRange r = [s rangeOfString:@"standardfeeds/"];
    if (r.location != NSNotFound) {
        NSString *type = [s substringFromIndex:r.location + r.length];
        // standardfeeds/[<region>/]<feed>[_<category>]
        NSArray *parts = [type componentsSeparatedByString:@"/"];
        type = [parts lastObject];
        NSRange q = [type rangeOfString:@"?"];
        if (q.location != NSNotFound) type = [type substringToIndex:q.location];
        [self tr_standardFeedOfType:type timeQualifier:[tq description] start:start delegate:delegate];
    } else if ([s rangeOfString:@"newsubscriptionvideos"].location != NSNotFound || [s rangeOfString:@"subscriptions"].location != NSNotFound) {
        [self tr_loadTVBrowseId:@"FEsubscriptions" params:nil key:@"acct:subs" start:start delegate:delegate];
    } else if ([s rangeOfString:@"watch_history"].location != NSNotFound || [s rangeOfString:@"history"].location != NSNotFound) {
        [self tr_loadTVBrowseId:@"FEhistory" params:nil key:@"acct:history" start:start delegate:delegate];
    } else if ([s rangeOfString:@"recommendations"].location != NSNotFound) {
        [self tr_loadTVBrowseId:@"FEwhat_to_watch" params:nil key:@"acct:recs" start:start delegate:delegate];
    } else if ([s rangeOfString:@"favorites"].location != NSNotFound) {
        [self tr_loadTVBrowseId:@"VLLL" params:@"cAc%253D" key:@"acct:fav" start:start delegate:delegate];
    } else if ([s rangeOfString:@"watch_later"].location != NSNotFound || [s rangeOfString:@"watchlater"].location != NSNotFound) {
        [self tr_loadTVBrowseId:@"FEmy_youtube" params:@"cAc%253D" key:@"acct:wl" start:start delegate:delegate];
    } else if ([s rangeOfString:@"/uploads"].location != NSNotFound) {
        NSRange u = [s rangeOfString:@"users/"];
        NSString *who = @"default";
        if (u.location != NSNotFound) {
            NSString *rest = [s substringFromIndex:u.location + u.length];
            who = [[rest componentsSeparatedByString:@"/"] firstObject];
        }
        if ([who isEqualToString:@"default"]) [self tr_loadMyVideosStart:start delegate:delegate];
        else {
            // channel IDs are case sensitive; take them from the original string
            NSString *orig = [base description];
            NSRange uo = [orig rangeOfString:@"users/" options:NSCaseInsensitiveSearch];
            NSString *cid = uo.location != NSNotFound ? [[[orig substringFromIndex:uo.location + uo.length] componentsSeparatedByString:@"/"] firstObject] : who;
            [self tr_loadWebBrowseId:cid params:@"EgZ2aWRlb3PyBgQKAjoA" key:[@"uploads:" stringByAppendingString:cid] start:start delegate:delegate];
        }
    } else if ([s rangeOfString:@"playlists/"].location != NSNotFound) {
        NSString *orig = [base description];
        NSRange po = [orig rangeOfString:@"playlists/" options:NSCaseInsensitiveSearch];
        NSString *pid = [[[[orig substringFromIndex:po.location + po.length] componentsSeparatedByString:@"?"] firstObject] componentsSeparatedByString:@"/"][0];
        if (TRCSignedIn() && !TRCIsPublicPlaylistGuess(pid)) [self tr_loadTVBrowseId:[@"VL" stringByAppendingString:pid] params:nil key:[@"pl:" stringByAppendingString:pid] start:start delegate:delegate];
        else [self tr_loadWebBrowseId:[@"VL" stringByAppendingString:pid] params:nil key:[@"pl:" stringByAppendingString:pid] start:start delegate:delegate];
    } else {
        // Anything else: report an empty list instead of hanging.
        NSLog(@"[TubeReplacerClassic] unhandled feed url %@", s);
        [self tr_deliverEmptyWithStart:start delegate:delegate];
    }
}

// Local history (and similar) asks for videos by ID.
- (void)searchForVideosWithIDs:(NSArray *)ids withDelegate:(id)delegate {
    NSArray *list = [[ids copy] autorelease];
    if (![list count]) { [self tr_deliverEmptyWithStart:1 delegate:delegate]; return; }
    id me = [self retain];
    id del = [delegate retain];
    [list retain];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSMutableArray *out = [NSMutableArray array];
        NSUInteger n = 0;
        for (id raw in list) {
            if (n++ >= 25) break;
            NSString *vid = [raw isKindOfClass:[NSString class]] ? raw : nil;
            if (!vid && [raw respondsToSelector:@selector(videoID)]) vid = [raw performSelector:@selector(videoID)];
            if (![vid length]) continue;
            @try {
                NSDictionary *j = TRCSyncPlayerRequest(vid, [YoutubeClientType webMobileClient]);
                NSDictionary *vd = [TRJSONUtils dictFromJSON:j keyPath:@"videoDetails"];
                if (![vd[@"videoId"] length]) continue;
                id v = TRCMakeVideo(vd[@"videoId"], vd[@"title"] ?: @"", vd[@"author"] ?: @"",
                                    TRCParseCount([vd[@"viewCount"] description]),
                                    (unsigned int)[vd[@"lengthSeconds"] longLongValue],
                                    [NSDate date], vd[@"shortDescription"], nil);
                if (v) [out addObject:v];
            } @catch (NSException *e) { NSLog(@"[TubeReplacerClassic] history item failed: %@", e); }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            TRCDeliver(me, del, out, 1, 0);
            [me release]; [del release]; [list release];
        });
    });
}

- (void)searchForFavoriteVideosStartingAtIndex:(unsigned int)start maxResults:(unsigned int)max withDelegate:(id)delegate {
    [self tr_loadTVBrowseId:@"VLLL" params:@"cAc%253D" key:@"acct:fav" start:start delegate:delegate];
}

- (void)searchForMyVideosStartingAtIndex:(unsigned int)start maxResults:(unsigned int)max withDelegate:(id)delegate {
    [self tr_loadMyVideosStart:start delegate:delegate];
}

- (void)searchForRecentVideosStartingAtIndex:(unsigned int)start maxResults:(unsigned int)max withDelegate:(id)delegate {
    [self tr_standardFeedOfType:@"most_recent" timeQualifier:nil start:start delegate:delegate];
}

- (void)searchForVideosFromWatchLaterPlaylistStartingAtIndex:(unsigned int)start maxResults:(unsigned int)max withDelegate:(id)delegate {
    [self tr_loadTVBrowseId:@"FEmy_youtube" params:@"cAc%253D" key:@"acct:wl" start:start delegate:delegate];
}

// The stock check expects an Atom response; accept any 200 for our requests.
- (BOOL)receivedValidResponse:(id)response {
    if (objc_getAssociatedObject(self, &kTRCInfoKey)) {
        if ([response isKindOfClass:[NSHTTPURLResponse class]]) return [(NSHTTPURLResponse *)response statusCode] == 200;
        return YES;
    }
    return %orig;
}

%end

#pragma mark - Response parsing

%hook YTFeedRequest

- (int)parseData:(NSData *)data {
    NSDictionary *info = objc_getAssociatedObject(self, &kTRCInfoKey);
    if (!info) return %orig;

    @try {
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![json isKindOfClass:[NSDictionary class]]) {
            NSLog(@"[TubeReplacerClassic] response was not JSON (%lu bytes)", (unsigned long)[data length]);
            return 1;
        }

        NSString *kind = info[@"kind"];
        unsigned int start = [info[@"start"] unsignedIntValue];
        NSMutableArray *videos = [NSMutableArray array];
        NSString *token = nil;

        if ([kind isEqualToString:@"video"]) {
            NSDictionary *vd = [TRJSONUtils dictFromJSON:json keyPath:@"videoDetails"];
            NSString *vid = vd[@"videoId"];
            if ([vid length]) {
                NSURL *stream = TRCStreamFromPlayer(json);
                NSString *type = TRCPrefs()[@"StreamType"];
                if ([type isEqualToString:@"tuberepair"] || [type isEqualToString:@"custom"]) stream = nil; // resolved lazily
                id v = TRCMakeVideo(vid, vd[@"title"] ?: @"", vd[@"author"] ?: @"",
                                    TRCParseCount([vd[@"viewCount"] description]),
                                    (unsigned int)[vd[@"lengthSeconds"] longLongValue],
                                    [NSDate date], vd[@"shortDescription"], stream);
                if (v) [videos addObject:v];
            }
        } else {
            NSMutableArray *items = [NSMutableArray array];
            TRCCollect(json, items, [NSMutableSet set]);
            for (NSDictionary *it in items) {
                id v = TRCMakeVideo(it[@"id"], it[@"title"], it[@"author"], [it[@"views"] unsignedIntValue],
                                    [it[@"duration"] unsignedIntValue], it[@"date"], nil, nil);
                if (v) [videos addObject:v];
            }
            token = TRCFindContinuation(json);
            NSString *key = info[@"key"];
            @synchronized (TRCTokens()) {
                if (token) TRCTokens()[key] = token; else [TRCTokens() removeObjectForKey:key];
            }
        }

        NSMutableArray *store = [self valueForKey:@"_videos"];
        if (![store isKindOfClass:[NSMutableArray class]]) {
            store = [NSMutableArray array];
            [self setValue:store forKey:@"_videos"];
        }
        [store removeAllObjects];
        [store addObjectsFromArray:videos];
        NSLog(@"[TubeReplacerClassic] parsed kind=%@ videos=%lu bytes=%lu next=%@",
              kind, (unsigned long)[videos count], (unsigned long)[data length], token ? @"yes" : @"no");

        unsigned int base = start > 0 ? start - 1 : 0;
        [self setValue:@(start) forKey:@"_startIndex"];
        [self setValue:@(base + (unsigned int)[videos count] + (token ? 100 : 0)) forKey:@"_totalResults"];
        return 0;
    } @catch (NSException *e) {
        NSLog(@"[TubeReplacerClassic] parse failed: %@", e);
        return 1;
    }
}

%end


#pragma mark - Connection diagnostics + trust (iOS 5 does not know today's root certificates)

%hook XMLSAXHTTPRequest

- (BOOL)connection:(NSURLConnection *)c canAuthenticateAgainstProtectionSpace:(NSURLProtectionSpace *)ps {
    if ([[ps authenticationMethod] isEqualToString:NSURLAuthenticationMethodServerTrust]) return YES;
    return %orig;
}

- (void)connection:(NSURLConnection *)c didReceiveAuthenticationChallenge:(NSURLAuthenticationChallenge *)ch {
    NSURLProtectionSpace *ps = [ch protectionSpace];
    if ([[ps authenticationMethod] isEqualToString:NSURLAuthenticationMethodServerTrust] && [ps serverTrust]) {
        NSLog(@"[TubeReplacerClassic] trusting %@ (server trust challenge)", [ps host]);
        [[ch sender] useCredential:[NSURLCredential credentialForTrust:[ps serverTrust]] forAuthenticationChallenge:ch];
        return;
    }
    %orig;
}

- (void)connection:(NSURLConnection *)c didFailWithError:(NSError *)e {
    NSLog(@"[TubeReplacerClassic] connection failed: %@ (%@)", e, [[c originalRequest] URL]);
    %orig;
}

- (void)connection:(NSURLConnection *)c didReceiveResponse:(NSURLResponse *)r {
    objc_setAssociatedObject(self, &kTRCGotResponseKey, [NSNumber numberWithBool:YES], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if ([r isKindOfClass:[NSHTTPURLResponse class]]) NSLog(@"[TubeReplacerClassic] HTTP %ld for %@", (long)[(NSHTTPURLResponse *)r statusCode], [r URL]);
    %orig;
}

%end

%ctor {
    if (kCFCoreFoundationVersionNumber >= 847.20) return;   // iOS 7 and newer: the classic app does not exist there
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    TRLegacyInit();
    %init;
    TRCInstallStreamHelpers();
    [pool drain];
}
