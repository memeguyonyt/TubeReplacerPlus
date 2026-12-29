// trc_it.m - InnerTube access, extraction of videos / playlists / channels, paging, stream choice
#import "trc.h"
#import <objc/runtime.h>
#import "TRRequestBuilder.h"
#import "TRJSONUtils.h"
#import "common/YoutubeClientType.h"
#import "common/tls/TRTLS.h"
#import "common/SABR/TRMuxer.h"

static NSString *const kTRCKey = @"AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8";

// a player answer turned down (not OK, or OK without streams)
static BOOL TRCRefused(NSDictionary *j) {
    NSDictionary *ps = [j isKindOfClass:[NSDictionary class]] && [j[@"playabilityStatus"] isKindOfClass:[NSDictionary class]] ? j[@"playabilityStatus"] : nil;
    if (!ps) return NO;
    return ![[ps[@"status"] description] isEqualToString:@"OK"] || ![j[@"streamingData"] isKindOfClass:[NSDictionary class]];
}
static BOOL TRCBotRefusal(NSDictionary *j) {
    NSString *r = [j isKindOfClass:[NSDictionary class]] ? [[j[@"playabilityStatus"] isKindOfClass:[NSDictionary class]] ? j[@"playabilityStatus"][@"reason"] : nil description] : nil;
    return [r rangeOfString:@"bot"].location != NSNotFound;
}
// the original audio only: players and the local streams pick the first audio track, often a dubbed language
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
        BOOL anyOrig = NO;
        for (NSDictionary *f in af) if ([f isKindOfClass:[NSDictionary class]] && [[f[@"mimeType"] description] hasPrefix:@"audio/"] && f[@"audioTrack"] && [TRCAudioText(f) rangeOfString:@"original"].location != NSNotFound) { anyOrig = YES; break; }
        NSMutableArray *keep = [NSMutableArray array];
        NSUInteger dropped = 0;
        for (NSDictionary *f in af) {
            BOOL audio = [f isKindOfClass:[NSDictionary class]] && [[f[@"mimeType"] description] hasPrefix:@"audio/"] && f[@"audioTrack"];
            NSString *t = audio ? TRCAudioText(f) : nil;
            BOOL dub = audio && (([f[@"audioTrack"][@"isAutoDubbed"] respondsToSelector:@selector(boolValue)] && [f[@"audioTrack"][@"isAutoDubbed"] boolValue])
                                 || [t rangeOfString:@"dubbed"].location != NSNotFound || [t rangeOfString:@"acont=descriptive"].location != NSNotFound || [t rangeOfString:@"acont=secondary"].location != NSNotFound);
            if (audio && (anyOrig ? [t rangeOfString:@"original"].location == NSNotFound : dub)) { dropped++; continue; }
            [keep addObject:f];
        }
        if (!dropped) return j;
        NSMutableDictionary *msd = [[sd mutableCopy] autorelease]; [msd setObject:keep forKey:@"adaptiveFormats"];
        NSMutableDictionary *mj = [[j mutableCopy] autorelease]; [mj setObject:msd forKey:@"streamingData"];
        TRCLog(@"audio: original audio kept, %lu dubbed / other-language stream(s) dropped", (unsigned long)dropped);
        return mj;
    } @catch (NSException *e) {}
    return j;
}

NSDictionary *TRCPost(NSString *endpoint, NSData *body, YoutubeClientType *client) {
    NSString *u = [NSString stringWithFormat:@"https://www.youtube.com/youtubei/v1/%@?key=%@&prettyPrint=false&noauth=1", endpoint, kTRCKey];
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:u] cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20.0];
    [r setHTTPMethod:@"POST"];
    [r setHTTPBody:body];
    [r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    if ([client.useragent length]) [r setValue:client.useragent forHTTPHeaderField:@"User-Agent"];
    [NSURLProtocol setProperty:@YES forKey:@"TRCSkip" inRequest:r];
    if (TRCAuthActive()) { [r setURL:[NSURL URLWithString:[NSString stringWithFormat:@"https://www.youtube.com/youtubei/v1/%@?key=%@&prettyPrint=false", endpoint, kTRCKey]]]; TRCAuthApply(r); }
    NSHTTPURLResponse *resp = nil; NSError *err = nil;
    NSInteger code = 0;
    // the tweak's own TLS first (old iOS reaches YouTube only with TLS 1.0), then the system's networking
    NSData *d = TRTLSAvailable() ? TRTLSSendRequest(r, &code) : nil;
    if (!d) { d = [NSURLConnection sendSynchronousRequest:r returningResponse:&resp error:&err]; code = [resp statusCode]; }
    if (!d) { TRCLog(@"%@ failed: %@", endpoint, err); return nil; }
    id j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    if (![j isKindOfClass:[NSDictionary class]]) { TRCLog(@"%@ answered %ld, %lu bytes, not JSON", endpoint, (long)code, (unsigned long)[d length]); return nil; }
    if ([endpoint isEqualToString:@"player"] && TRCRefused(j)) {
        // turned down: once more the way the YouTube app asks (the system's networking, without this app's cookies)
        NSMutableURLRequest *r2 = [[r mutableCopy] autorelease];
        [r2 setHTTPShouldHandleCookies:NO];
        NSHTTPURLResponse *resp2 = nil;
        NSData *d2 = [NSURLConnection sendSynchronousRequest:r2 returningResponse:&resp2 error:nil];
        id j2 = d2 ? [NSJSONSerialization JSONObjectWithData:d2 options:0 error:nil] : nil;
        if ([j2 isKindOfClass:[NSDictionary class]]) {
            TRCLog(@"player via %@ the YouTube app's way: %@ (%@)", client.name ?: @"?", j2[@"playabilityStatus"][@"status"] ?: @"no answer", j2[@"playabilityStatus"][@"reason"] ?: @"-");
            if (!TRCRefused(j2)) j = j2;
        }
    }
    if ([endpoint isEqualToString:@"player"]) j = TRCOriginalAudio(j);
    return j;
}

#pragma mark - text helpers

static NSString *TRCText(id t) {
    if ([t isKindOfClass:[NSString class]]) return t;
    if (![t isKindOfClass:[NSDictionary class]]) return nil;
    if ([t[@"simpleText"] isKindOfClass:[NSString class]]) return t[@"simpleText"];
    if ([t[@"content"] isKindOfClass:[NSString class]]) return t[@"content"];
    NSArray *runs = t[@"runs"];
    if ([runs isKindOfClass:[NSArray class]]) {
        NSMutableString *s = [NSMutableString string];
        for (id r in runs) if ([r isKindOfClass:[NSDictionary class]] && [r[@"text"] isKindOfClass:[NSString class]]) [s appendString:r[@"text"]];
        return s;
    }
    return nil;
}

static NSString *TRCBrowseId(id t) {
    if (![t isKindOfClass:[NSDictionary class]]) return nil;
    for (id r in ([t[@"runs"] isKindOfClass:[NSArray class]] ? t[@"runs"] : @[])) {
        id b = r[@"navigationEndpoint"][@"browseEndpoint"][@"browseId"];
        if ([b isKindOfClass:[NSString class]]) return b;
    }
    return nil;
}

static long long TRCCount(NSString *s) {
    if (![s length]) return 0;
    NSScanner *sc = [NSScanner scannerWithString:s];
    NSCharacterSet *skip = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789."] invertedSet];
    NSMutableString *num = [NSMutableString string];
    NSUInteger i = 0;
    while (i < [s length] && [skip characterIsMember:[s characterAtIndex:i]]) i++;
    for (; i < [s length]; i++) {
        unichar c = [s characterAtIndex:i];
        if ((c >= '0' && c <= '9') || c == '.') [num appendFormat:@"%C", c];
        else if (c == ',') continue;
        else break;
    }
    (void)sc;
    double v = [num doubleValue];
    if (i < [s length]) {
        unichar u = [[s uppercaseString] characterAtIndex:i];
        if (u == 'K') v *= 1e3; else if (u == 'M') v *= 1e6; else if (u == 'B') v *= 1e9;
    }
    return (long long)v;
}

static NSInteger TRCClock(NSString *s) { // "1:02:03" -> seconds
    if (![s length]) return 0;
    NSInteger t = 0;
    for (NSString *p in [s componentsSeparatedByString:@":"]) t = t * 60 + [p integerValue];
    return t;
}

static BOOL TRCLooksLikeClock(NSString *s) {
    if ([s length] < 4 || [s length] > 9) return NO;
    if ([s rangeOfString:@":"].location == NSNotFound) return NO;
    NSCharacterSet *bad = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789:"] invertedSet];
    return [s rangeOfCharacterFromSet:bad].location == NSNotFound;
}

static NSDate *TRCRelativeDate(NSString *s) {
    if (![s length]) return nil;
    NSString *l = [s lowercaseString];
    NSInteger n = 0; NSScanner *sc = [NSScanner scannerWithString:l];
    NSCharacterSet *digits = [NSCharacterSet decimalDigitCharacterSet];
    [sc scanUpToCharactersFromSet:digits intoString:NULL];
    if (![sc scanInteger:&n]) { if ([l rangeOfString:@"yesterday"].location != NSNotFound) n = 1; else n = 1; }
    double unit = 86400;
    if ([l rangeOfString:@"second"].location != NSNotFound) unit = 1;
    else if ([l rangeOfString:@"minute"].location != NSNotFound) unit = 60;
    else if ([l rangeOfString:@"hour"].location != NSNotFound) unit = 3600;
    else if ([l rangeOfString:@"day"].location != NSNotFound) unit = 86400;
    else if ([l rangeOfString:@"week"].location != NSNotFound) unit = 7 * 86400;
    else if ([l rangeOfString:@"month"].location != NSNotFound) unit = 30 * 86400;
    else if ([l rangeOfString:@"year"].location != NSNotFound) unit = 365 * 86400;
    else return nil;
    return [NSDate dateWithTimeIntervalSinceNow:-(double)n * unit];
}

static NSString *TRCAbsURL(NSString *u) { return [u hasPrefix:@"//"] ? [@"https:" stringByAppendingString:u] : u; }

#pragma mark - extraction

static void TRCWalkStrings(id n, void (^f)(NSString *), int depth) {
    if (depth > 12) return;
    if ([n isKindOfClass:[NSString class]]) f(n);
    else if ([n isKindOfClass:[NSArray class]]) for (id x in n) TRCWalkStrings(x, f, depth + 1);
    else if ([n isKindOfClass:[NSDictionary class]]) for (id k in n) TRCWalkStrings(n[k], f, depth + 1);
}

static NSDictionary *TRCVideoFromRenderer(NSDictionary *r) {
    NSString *vid = r[@"videoId"];
    if (![vid isKindOfClass:[NSString class]] || ![vid length]) return nil;
    NSString *title = TRCText(r[@"title"]);
    if (![title length]) title = TRCText(r[@"headline"]);
    NSDictionary *byline = r[@"ownerText"] ?: r[@"longBylineText"] ?: r[@"shortBylineText"];
    NSString *author = TRCText(byline);
    NSString *aid = TRCBrowseId(byline);
    NSString *viewsText = TRCText(r[@"viewCountText"]) ?: TRCText(r[@"shortViewCountText"]);
    NSString *dur = TRCText(r[@"lengthText"]);
    if (![dur length]) {
        for (NSDictionary *o in ([r[@"thumbnailOverlays"] isKindOfClass:[NSArray class]] ? r[@"thumbnailOverlays"] : @[])) {
            NSString *t = TRCText(o[@"thumbnailOverlayTimeStatusRenderer"][@"text"]);
            if ([t length]) { dur = t; break; }
        }
    }
    NSString *pub = TRCText(r[@"publishedTimeText"]);
    NSString *desc = TRCText(r[@"descriptionSnippet"]);
    if (![desc length]) for (NSDictionary *m in ([r[@"detailedMetadataSnippets"] isKindOfClass:[NSArray class]] ? r[@"detailedMetadataSnippets"] : @[])) { desc = TRCText(m[@"snippetText"]); if ([desc length]) break; }
    NSMutableDictionary *v = [NSMutableDictionary dictionary];
    v[@"id"] = vid; v[@"title"] = title ?: @"";
    v[@"author"] = author ?: @""; if ([aid length]) v[@"authorId"] = aid;
    v[@"views"] = @(TRCCount(viewsText));
    v[@"duration"] = @(TRCClock(dur));
    NSDate *d = TRCRelativeDate(pub); if (d) v[@"published"] = d;
    if ([desc length]) v[@"desc"] = desc;
    return v;
}

static NSDictionary *TRCItemFromLockup(NSDictionary *r) {
    NSString *cid = r[@"contentId"], *ct = r[@"contentType"];
    if (![cid length]) return nil;
    NSDictionary *md = r[@"metadata"][@"lockupMetadataViewModel"];
    NSString *title = TRCText(md[@"title"]);
    NSMutableArray *parts = [NSMutableArray array];
    for (NSDictionary *row in ([md[@"metadata"][@"contentMetadataViewModel"][@"metadataRows"] isKindOfClass:[NSArray class]] ? md[@"metadata"][@"contentMetadataViewModel"][@"metadataRows"] : @[]))
        for (NSDictionary *p in ([row[@"metadataParts"] isKindOfClass:[NSArray class]] ? row[@"metadataParts"] : @[])) { NSString *t = TRCText(p[@"text"]); if ([t length]) [parts addObject:t]; }
    __block NSString *clock = nil, *vidsText = nil;
    TRCWalkStrings(r[@"contentImage"], ^(NSString *s) {
        if (!clock && TRCLooksLikeClock(s)) clock = s;
        if (!vidsText && ([s hasSuffix:@" videos"] || [s hasSuffix:@" video"])) vidsText = s;
    }, 0);
    NSString *thumb = nil;
    NSArray *sources = r[@"contentImage"][@"thumbnailViewModel"][@"image"][@"sources"] ?: r[@"contentImage"][@"collectionThumbnailViewModel"][@"primaryThumbnail"][@"thumbnailViewModel"][@"image"][@"sources"];
    if ([sources isKindOfClass:[NSArray class]] && [sources count]) thumb = TRCAbsURL([sources lastObject][@"url"]);
    if ([ct rangeOfString:@"VIDEO"].location != NSNotFound) {
        NSMutableDictionary *v = [NSMutableDictionary dictionary];
        v[@"id"] = cid; v[@"title"] = title ?: @"";
        v[@"author"] = [parts count] ? parts[0] : @"";
        for (NSString *p in parts) {
            if ([p rangeOfString:@"view"].location != NSNotFound || [p rangeOfString:@"watching"].location != NSNotFound) v[@"views"] = @(TRCCount(p));
            else if ([p rangeOfString:@"ago"].location != NSNotFound) { NSDate *d = TRCRelativeDate(p); if (d) v[@"published"] = d; }
        }
        v[@"duration"] = @(TRCClock(clock));
        return v;
    }
    if ([ct rangeOfString:@"PLAYLIST"].location != NSNotFound || [ct rangeOfString:@"PODCAST"].location != NSNotFound) {
        NSMutableDictionary *p = [NSMutableDictionary dictionary];
        p[@"plid"] = cid; p[@"title"] = title ?: @"";
        p[@"count"] = @(TRCCount(vidsText));
        if ([parts count]) p[@"author"] = parts[0];
        if (thumb) p[@"thumb"] = thumb;
        return p;
    }
    if ([ct rangeOfString:@"CHANNEL"].location != NSNotFound) {
        NSMutableDictionary *c = [NSMutableDictionary dictionary];
        c[@"cid"] = cid; c[@"title"] = title ?: @"";
        if (thumb) c[@"thumb"] = thumb;
        return c;
    }
    return nil;
}

static NSString *TRCContinuationToken(NSDictionary *cir) {
    NSString *t = cir[@"continuationEndpoint"][@"continuationCommand"][@"token"];
    if ([t isKindOfClass:[NSString class]]) return t;
    for (NSDictionary *c in ([cir[@"continuationEndpoint"][@"commandExecutorCommand"][@"commands"] isKindOfClass:[NSArray class]] ? cir[@"continuationEndpoint"][@"commandExecutorCommand"][@"commands"] : @[]))
        if ([c[@"continuationCommand"][@"token"] isKindOfClass:[NSString class]]) return c[@"continuationCommand"][@"token"];
    return nil;
}

// kind: video / playlist / channel / any. Items keep the order of the response.
static void TRCCollect(id n, NSString *kind, NSMutableArray *out, NSString **token, int depth) {
    if (depth > 40) return;
    if ([n isKindOfClass:[NSArray class]]) { for (id x in n) TRCCollect(x, kind, out, token, depth + 1); return; }
    if (![n isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *d = n;
    BOOL wantV = [kind isEqualToString:@"video"] || [kind isEqualToString:@"any"];
    BOOL wantP = [kind isEqualToString:@"playlist"] || [kind isEqualToString:@"any"];
    BOOL wantC = [kind isEqualToString:@"channel"] || [kind isEqualToString:@"any"];
    for (NSString *k in @[ @"videoRenderer", @"compactVideoRenderer", @"gridVideoRenderer", @"playlistVideoRenderer", @"videoWithContextRenderer", @"playlistPanelVideoRenderer" ]) {
        NSDictionary *r = d[k];
        if ([r isKindOfClass:[NSDictionary class]]) {
            if (wantV) { NSDictionary *v = TRCVideoFromRenderer(r); if (v && [v[@"title"] length]) [out addObject:v]; }
            return;
        }
    }
    for (NSString *k in @[ @"playlistRenderer", @"gridPlaylistRenderer", @"compactPlaylistRenderer", @"radioRenderer" ]) {
        NSDictionary *r = d[k];
        if ([r isKindOfClass:[NSDictionary class]]) {
            if (wantP && [r[@"playlistId"] length]) {
                NSMutableDictionary *p = [NSMutableDictionary dictionary];
                p[@"plid"] = r[@"playlistId"]; p[@"title"] = TRCText(r[@"title"]) ?: @"";
                NSString *cnt = r[@"videoCount"] ?: TRCText(r[@"videoCountText"]) ?: TRCText(r[@"videoCountShortText"]);
                p[@"count"] = @(TRCCount([cnt description]));
                NSString *a = TRCText(r[@"shortBylineText"] ?: r[@"longBylineText"]); if (a) p[@"author"] = a;
                NSArray *th = r[@"thumbnails"][0][@"thumbnails"] ?: r[@"thumbnail"][@"thumbnails"];
                if ([th isKindOfClass:[NSArray class]] && [th count]) p[@"thumb"] = TRCAbsURL([th lastObject][@"url"]);
                [out addObject:p];
            }
            return;
        }
    }
    for (NSString *k in @[ @"channelRenderer", @"gridChannelRenderer" ]) {
        NSDictionary *r = d[k];
        if ([r isKindOfClass:[NSDictionary class]]) {
            if (wantC && [r[@"channelId"] length]) {
                NSMutableDictionary *c = [NSMutableDictionary dictionary];
                c[@"cid"] = r[@"channelId"]; c[@"title"] = TRCText(r[@"title"]) ?: @"";
                NSArray *th = r[@"thumbnail"][@"thumbnails"];
                if ([th isKindOfClass:[NSArray class]] && [th count]) c[@"thumb"] = TRCAbsURL([th lastObject][@"url"]);
                NSString *ds = TRCText(r[@"descriptionSnippet"]); if (ds) c[@"desc"] = ds;
                NSString *sb = TRCText(r[@"subscriberCountText"]), *vc = TRCText(r[@"videoCountText"]);
                if ([sb rangeOfString:@"subscriber"].location != NSNotFound) c[@"subs"] = @(TRCCount(sb));
                else if ([vc rangeOfString:@"subscriber"].location != NSNotFound) c[@"subs"] = @(TRCCount(vc));
                [out addObject:c];
            }
            return;
        }
    }
    if ([d[@"lockupViewModel"] isKindOfClass:[NSDictionary class]]) {
        NSDictionary *it = TRCItemFromLockup(d[@"lockupViewModel"]);
        if (it) {
            if (it[@"plid"] ? wantP : (it[@"cid"] ? wantC : wantV)) [out addObject:it];
        }
        return;
    }
    if ([d[@"continuationItemRenderer"] isKindOfClass:[NSDictionary class]]) {
        NSString *t = TRCContinuationToken(d[@"continuationItemRenderer"]);
        if (t && token && !*token) *token = t;
        return;
    }
    if ([d[@"reelItemRenderer"] isKindOfClass:[NSDictionary class]] || [d[@"shortsLockupViewModel"] isKindOfClass:[NSDictionary class]]) return;
    for (id k in d) TRCCollect(d[k], kind, out, token, depth + 1);
}

#pragma mark - paged lists

@interface TRCList : NSObject {
@public
    NSMutableArray *items;
    NSString *token, *endpoint, *kind;
    NSData *(^firstBody)(void);
    YoutubeClientType *client;
    BOOL started, done;
    NSDate *stamp;
}
@end
@implementation TRCList
- (void)dealloc { [items release]; [token release]; [endpoint release]; [kind release]; [firstBody release]; [client release]; [stamp release]; [super dealloc]; }
@end

NSArray *TRCListItems(NSString *key, NSString *kind, NSInteger start, NSInteger max, BOOL *hasMore,
                      NSString *endpoint, NSData *(^firstBody)(void), YoutubeClientType *client) {
    static NSMutableDictionary *lists = nil;
    static NSObject *lock = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lists = [[NSMutableDictionary alloc] init]; lock = [[NSObject alloc] init]; });
    if (start < 1) start = 1;
    if (max < 1) max = 25;
    TRCList *l = nil;
    @synchronized (lock) {
        l = lists[key];
        if (l && [[NSDate date] timeIntervalSinceDate:l->stamp] > 900) { [lists removeObjectForKey:key]; l = nil; }
        if (!l) {
            l = [[[TRCList alloc] init] autorelease];
            l->items = [[NSMutableArray alloc] init]; l->endpoint = [endpoint copy]; l->kind = [kind copy];
            l->firstBody = [firstBody copy]; l->client = [client retain]; l->stamp = [[NSDate date] retain];
            lists[key] = l;
            while ([lists count] > 40) { NSString *k0 = [lists allKeys][0]; if ([k0 isEqualToString:key]) break; [lists removeObjectForKey:k0]; }
        }
    }
    NSArray *slice = nil;
    @synchronized (l) {
        NSInteger need = start - 1 + max;
        int pages = 0;
        while ((NSInteger)[l->items count] < need && !l->done && pages < 8) {
            NSData *body = nil;
            if (!l->started) body = l->firstBody ? l->firstBody() : nil;
            else if ([l->token length]) body = [TRRequestBuilder continueWithContext:l->token client:l->client];
            if (!body) { l->done = YES; break; }
            NSDictionary *j = TRCPost(l->endpoint, body, l->client);
            l->started = YES;
            pages++;
            if (!j) { l->done = YES; break; }
            NSString *tok = nil;
            NSMutableArray *got = [NSMutableArray array];
            TRCCollect(j, l->kind, got, &tok, 0);
            // a continuation page repeats nothing; the first page may repeat items across shelves
            NSMutableSet *seen = [NSMutableSet set];
            for (NSDictionary *x in l->items) { id k = x[@"id"] ?: x[@"plid"] ?: x[@"cid"]; if (k) [seen addObject:k]; }
            for (NSDictionary *x in got) { id k = x[@"id"] ?: x[@"plid"] ?: x[@"cid"]; if (k && [seen containsObject:k]) continue; if (k) [seen addObject:k]; [l->items addObject:x]; }
            [l->token release]; l->token = [tok copy];
            if (![tok length] || ![got count]) l->done = YES;
        }
        NSInteger from = start - 1, cnt = (NSInteger)[l->items count];
        if (from >= cnt) slice = @[];
        else slice = [l->items subarrayWithRange:NSMakeRange(from, MIN(max, cnt - from))];
        if (hasMore) *hasMore = (from + max < cnt) || !l->done;
    }
    return slice;
}

#pragma mark - feeds

NSArray *TRCSearch(NSString *q, NSString *kind, int sortBy, NSInteger start, NSInteger max, BOOL *hasMore) {
    int type = [kind isEqualToString:@"playlist"] ? 3 : ([kind isEqualToString:@"channel"] ? 2 : 1);
    YoutubeClientType *c = [YoutubeClientType webClient];
    NSString *key = [NSString stringWithFormat:@"s|%@|%d|%d", q, type, sortBy];
    return TRCListItems(key, kind, start, max, hasMore, @"search", ^NSData *{ return [TRRequestBuilder searchBodyWithQuery:q type:type sortBy:sortBy duration:0 hasCC:NO posted:0 client:c]; }, c);
}

NSArray *TRCPlaylistVideos(NSString *pid, NSInteger start, NSInteger max, BOOL *hasMore) {
    YoutubeClientType *c = [YoutubeClientType webClient];
    NSString *bid = [pid hasPrefix:@"VL"] ? pid : [@"VL" stringByAppendingString:pid];
    NSArray *items = TRCListItems([@"pl|" stringByAppendingString:pid], @"video", start, max, hasMore, @"browse", ^NSData *{ return [TRRequestBuilder browseBodyWithId:bid params:nil client:c]; }, c);
    NSMutableArray *o = [NSMutableArray array];
    NSInteger pos = start;
    for (NSDictionary *v in items) { NSMutableDictionary *m = [[v mutableCopy] autorelease]; m[@"position"] = @(pos++); [o addObject:m]; }
    return o;
}

NSArray *TRCChannelUploads(NSString *cid, NSInteger start, NSInteger max, BOOL *hasMore) {
    YoutubeClientType *c = [YoutubeClientType webClient];
    // the channel's own "UU" uploads playlist lists newest first and pages reliably
    if ([cid hasPrefix:@"UC"] && [cid length] > 2) return TRCPlaylistVideos([@"UU" stringByAppendingString:[cid substringFromIndex:2]], start, max, hasMore);
    return TRCListItems([@"up|" stringByAppendingString:cid], @"video", start, max, hasMore, @"browse", ^NSData *{ return [TRRequestBuilder browseBodyWithId:cid params:@"EgZ2aWRlb3PyBgQKAjoA" client:c]; }, c);
}

NSArray *TRCChannelPlaylists(NSString *cid, NSInteger start, NSInteger max, BOOL *hasMore) {
    YoutubeClientType *c = [YoutubeClientType webClient];
    return TRCListItems([@"cpl|" stringByAppendingString:cid], @"playlist", start, max, hasMore, @"browse", ^NSData *{ return [TRRequestBuilder browseBodyWithId:cid params:@"EglwbGF5bGlzdHPyBgQKAkIA" client:c]; }, c);
}

NSArray *TRCTrending(NSInteger start, NSInteger max, BOOL *hasMore) {
    YoutubeClientType *c = [YoutubeClientType webClient];
    NSArray *r = TRCListItems(@"trend", @"video", start, max, hasMore, @"browse", ^NSData *{ return [TRRequestBuilder browseBodyWithId:@"FEtrending" params:nil client:c]; }, c);
    if ([r count] || start > 1) return r;
    r = TRCListItems(@"home", @"video", start, max, hasMore, @"browse", ^NSData *{ return [TRRequestBuilder browseBodyWithId:@"FEwhat_to_watch" params:nil client:c]; }, c);
    if ([r count]) return r;
    return TRCSearch(@"popular videos", @"video", 3, start, max, hasMore);
}

NSArray *TRCRelated(NSString *vid, NSInteger start, NSInteger max, BOOL *hasMore) {
    YoutubeClientType *c = [YoutubeClientType webClient];
    NSArray *r = TRCListItems([@"rel|" stringByAppendingString:vid], @"video", start, max, hasMore, @"next", ^NSData *{ return [TRRequestBuilder nextBodyWithVideoId:vid client:c]; }, c);
    NSMutableArray *o = [NSMutableArray array];
    for (NSDictionary *v in r) if (![v[@"id"] isEqualToString:vid]) [o addObject:v];
    return o;
}

NSString *TRCResolveChannelId(NSString *name) {
    if (![name length] || [name isEqualToString:@"default"]) return nil;
    if ([name hasPrefix:@"UC"] && [name length] == 24) return name;
    static NSMutableDictionary *cache = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [[NSMutableDictionary alloc] init]; });
    @synchronized (cache) { if (cache[name]) return cache[name]; }
    YoutubeClientType *c = [YoutubeClientType webClient];
    NSMutableDictionary *body = [TRRequestBuilder baseBodyWithClient:c];
    NSString *u = [name hasPrefix:@"@"] ? [@"https://www.youtube.com/" stringByAppendingString:name] : [@"https://www.youtube.com/user/" stringByAppendingString:name];
    body[@"url"] = u;
    NSDictionary *j = TRCPost(@"navigation/resolve_url", [TRRequestBuilder serializeBody:body], c);
    NSString *cid = j[@"endpoint"][@"browseEndpoint"][@"browseId"];
    if (![cid length]) { // maybe a handle without the @
        body[@"url"] = [@"https://www.youtube.com/@" stringByAppendingString:name];
        j = TRCPost(@"navigation/resolve_url", [TRRequestBuilder serializeBody:body], c);
        cid = j[@"endpoint"][@"browseEndpoint"][@"browseId"];
    }
    if ([cid length]) @synchronized (cache) { cache[name] = cid; }
    return cid;
}

NSDictionary *TRCChannelInfo(NSString *cid) {
    YoutubeClientType *c = [YoutubeClientType webClient];
    NSDictionary *j = TRCPost(@"browse", [TRRequestBuilder browseBodyWithId:cid params:nil client:c], c);
    if (!j) return nil;
    NSMutableDictionary *o = [NSMutableDictionary dictionary];
    NSDictionary *md = j[@"metadata"][@"channelMetadataRenderer"];
    o[@"cid"] = cid;
    o[@"title"] = md[@"title"] ?: @"";
    if ([md[@"description"] length]) o[@"desc"] = md[@"description"];
    NSArray *th = md[@"avatar"][@"thumbnails"];
    if ([th isKindOfClass:[NSArray class]] && [th count]) o[@"thumb"] = TRCAbsURL([th lastObject][@"url"]);
    __block NSString *subs = nil;
    TRCWalkStrings(j[@"header"], ^(NSString *s) { if (!subs && [s rangeOfString:@"subscriber"].location != NSNotFound) subs = s; }, 0);
    if (subs) o[@"subs"] = @(TRCCount(subs));
    if (![o[@"title"] length]) {
        NSString *t = TRCText(j[@"header"][@"c4TabbedHeaderRenderer"][@"title"]) ?: TRCText(j[@"header"][@"pageHeaderRenderer"][@"pageTitle"]);
        if (t) o[@"title"] = t;
    }
    return o;
}

#pragma mark - single video

static NSMutableDictionary *TRCPlayerCache(void) {
    static NSMutableDictionary *c = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ c = [[NSMutableDictionary alloc] init]; });
    return c;
}

static NSDictionary *TRCPlayer(NSString *vid, YoutubeClientType *client, NSString *tag) {
    NSString *key = [NSString stringWithFormat:@"%@|%@", vid, tag];
    NSMutableDictionary *cache = TRCPlayerCache();
    @synchronized (cache) {
        NSDictionary *e = cache[key];
        if (e && [[NSDate date] timeIntervalSinceDate:e[@"t"]] < 240) return e[@"j"];
    }
    NSData *body = [TRRequestBuilder playerBodyWithVideoId:vid poToken:nil signatureTimestamp:nil client:client];
    NSDictionary *j = TRCPost(@"player", body, client);
    if (j) @synchronized (cache) {
        if ([cache count] > 60) [cache removeAllObjects];
        cache[key] = @{ @"j": j, @"t": [NSDate date] };
    }
    return j;
}

void TRCForgetPlayer(NSString *vid) {
    NSMutableDictionary *cache = TRCPlayerCache();
    @synchronized (cache) { for (NSString *k in [cache allKeys]) if ([k hasPrefix:[vid stringByAppendingString:@"|"]]) [cache removeObjectForKey:k]; }
}

NSDictionary *TRCVideoDetails(NSString *vid) {
    NSDictionary *j = TRCPlayer(vid, [YoutubeClientType webClient], @"web");
    NSDictionary *vd = j[@"videoDetails"];
    if (![vd isKindOfClass:[NSDictionary class]]) {
        j = TRCPlayer(vid, [YoutubeClientType androidVrClient], @"vr");
        vd = j[@"videoDetails"];
    }
    if (![vd isKindOfClass:[NSDictionary class]]) return nil;
    NSMutableDictionary *v = [NSMutableDictionary dictionary];
    v[@"id"] = vid; v[@"title"] = vd[@"title"] ?: @"";
    v[@"author"] = vd[@"author"] ?: @""; if ([vd[@"channelId"] length]) v[@"authorId"] = vd[@"channelId"];
    v[@"views"] = @([vd[@"viewCount"] longLongValue]);
    v[@"duration"] = @([vd[@"lengthSeconds"] longLongValue]);
    if ([vd[@"shortDescription"] length]) v[@"desc"] = vd[@"shortDescription"];
    if ([vd[@"keywords"] isKindOfClass:[NSArray class]]) v[@"keywords"] = vd[@"keywords"];
    NSDictionary *mf = j[@"microformat"][@"playerMicroformatRenderer"];
    NSString *pd = mf[@"publishDate"] ?: mf[@"uploadDate"];
    if ([pd length] >= 10) {
        NSDateFormatter *f = [[[NSDateFormatter alloc] init] autorelease];
        [f setLocale:[[[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"] autorelease]];
        [f setTimeZone:[NSTimeZone timeZoneWithName:@"UTC"]];
        [f setDateFormat:@"yyyy-MM-dd"];
        NSDate *d = [f dateFromString:[pd substringToIndex:10]]; if (d) v[@"published"] = d;
    }
    if ([mf[@"category"] length]) v[@"category"] = mf[@"category"];
    if (j[@"playabilityStatus"][@"status"] && ![j[@"playabilityStatus"][@"status"] isEqualToString:@"OK"]) v[@"unplayable"] = j[@"playabilityStatus"][@"reason"] ?: j[@"playabilityStatus"][@"status"];
    return v;
}

static NSDictionary *TRCPickMuxed(NSDictionary *j) {
    NSArray *formats = j[@"streamingData"][@"formats"];
    NSDictionary *best = nil;
    for (NSDictionary *f in ([formats isKindOfClass:[NSArray class]] ? formats : @[])) {
        NSString *url = f[@"url"], *mime = f[@"mimeType"];
        if (![url length] || ![mime length]) continue;
        if (![mime hasPrefix:@"video/mp4"] || [mime rangeOfString:@"mp4a"].location == NSNotFound || [mime rangeOfString:@"avc1"].location == NSNotFound) continue;
        if (!best || [[f[@"itag"] description] isEqualToString:@"18"]) best = f;
        if ([[f[@"itag"] description] isEqualToString:@"18"]) break;
    }
    return best;
}

// "Sign in to confirm you're not a bot": the YouTube app tweak gets past it (googleapp/playerservice.x TRBotCheckFallback) by first
// taking an anonymous visitor id (visitor_id), then asking the player again with it (context + X-Goog-Visitor-Id), with the
// client name / version headers, as the current Android / iOS / visionOS / TV apps, on youtubei.googleapis.com and www.youtube.com.
// The clients here asked with none of that, so YouTube turned every one of them down.
static NSString *gTRCVisitor = nil;
// the devices these players speak as (TubeX's way): picked again with each new visitor id
static const struct { const char *model, *version, *ua; } kTRCIOS[] = {
    { "iPhone16,2", "18.3.2.22D82", "18_3_2" }, { "iPhone16,1", "18.1.1.22B91", "18_1_1" }, { "iPhone15,3", "17.6.1.21G93", "17_6_1" },
    { "iPhone17,1", "18.2.1.22C161", "18_2_1" }, { "iPhone15,2", "18.0.22A3354", "18_0" }, { "iPhone14,5", "17.5.1.21F90", "17_5_1" },
};
static const char *kTRCTizen[] = { "6.0", "5.5", "6.5" };
static const struct { const char *os, *safari; } kTRCVision[] = { { "1.0.21N305", "17.4" }, { "1.1.21O211", "17.4" }, { "1.2.21O589", "17.5" }, { "1.3.21O771", "17.5" } };
static const struct { const char *version; int sdk; } kTRCAndroid[] = { { "11", 30 }, { "12", 31 }, { "13", 33 }, { "14", 34 } };
static int gTRCDev[4];
static void TRCPickDevice(void) {
    @synchronized ([NSNumber class]) { gTRCDev[0] = arc4random() % 6; gTRCDev[1] = arc4random() % 3; gTRCDev[2] = arc4random() % 4; gTRCDev[3] = arc4random() % 4; }
}
static NSDictionary *TRCBotClient(int c) {
    int i, t, v, a;
    @synchronized ([NSNumber class]) { i = gTRCDev[0]; t = gTRCDev[1]; v = gTRCDev[2]; a = gTRCDev[3]; }
    switch (c) {
        case 3: return @{ @"clientName": @"ANDROID", @"clientVersion": @"20.10.38", @"androidSdkVersion": @(kTRCAndroid[a].sdk), @"osName": @"Android", @"osVersion": [NSString stringWithUTF8String:kTRCAndroid[a].version],
                          @"ua": [NSString stringWithFormat:@"com.google.android.youtube/20.10.38 (Linux; U; Android %s) gzip", kTRCAndroid[a].version] };
        case 5: return @{ @"clientName": @"IOS", @"clientVersion": @"20.10.4", @"deviceMake": @"Apple", @"deviceModel": [NSString stringWithUTF8String:kTRCIOS[i].model], @"osName": @"iPhone",
                          @"osVersion": [NSString stringWithUTF8String:kTRCIOS[i].version],
                          @"ua": [NSString stringWithFormat:@"com.google.ios.youtube/20.10.4 (%s; U; CPU iOS %s like Mac OS X;)", kTRCIOS[i].model, kTRCIOS[i].ua] };
        case 101: return @{ @"clientName": @"VISIONOS", @"clientVersion": @"0.1", @"deviceMake": @"Apple", @"deviceModel": @"RealityDevice14,1", @"osName": @"visionOS",
                            @"osVersion": [NSString stringWithUTF8String:kTRCVision[v].os],
                            @"ua": [NSString stringWithFormat:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/%s Safari/605.1.15", kTRCVision[v].safari] };
        case 7: return @{ @"clientName": @"TVHTML5", @"clientVersion": @"7.20250209.19.00", @"platform": @"TV", @"deviceMake": @"Samsung", @"deviceModel": @"SmartTV", @"osName": @"Tizen",
                          @"osVersion": [NSString stringWithUTF8String:kTRCTizen[t]],
                          @"ua": [NSString stringWithFormat:@"Mozilla/5.0 (SMART-TV; Linux; Tizen %s) AppleWebKit/537.36 (KHTML, like Gecko) SamsungBrowser/4.0 Chrome/76.0.3809.146 TV Safari/537.36", kTRCTizen[t]] };
        default: return @{ @"clientName": @"WEB", @"clientVersion": @"2.20250312.04.00",
                           @"ua": @"Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36" };
    }
}
static NSDictionary *TRCBotCall(NSString *endpoint, NSDictionary *body, int c, NSString *host) {
    NSMutableDictionary *client = [[TRCBotClient(c) mutableCopy] autorelease];
    NSString *ua = [[client[@"ua"] retain] autorelease]; [client removeObjectForKey:@"ua"];
    client[@"hl"] = @"en"; client[@"gl"] = @"US";
    NSString *vd = nil; @synchronized ([NSNull class]) { vd = [[gTRCVisitor retain] autorelease]; }
    if ([vd length]) client[@"visitorData"] = vd;
    NSMutableDictionary *b = [NSMutableDictionary dictionaryWithDictionary:body ?: @{}];
    b[@"context"] = @{ @"client": client };
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"https://%@/youtubei/v1/%@?prettyPrint=false", host, endpoint]]
                                                     cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20.0];
    [r setHTTPMethod:@"POST"];
    [r setHTTPBody:[NSJSONSerialization dataWithJSONObject:b options:0 error:nil]];
    [r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [r setValue:ua forHTTPHeaderField:@"User-Agent"];
    [r setValue:[NSString stringWithFormat:@"%d", c] forHTTPHeaderField:@"X-YouTube-Client-Name"];
    [r setValue:client[@"clientVersion"] forHTTPHeaderField:@"X-YouTube-Client-Version"];
    [r setValue:@"https://www.youtube.com" forHTTPHeaderField:@"Origin"];
    if ([vd length]) [r setValue:vd forHTTPHeaderField:@"X-Goog-Visitor-Id"];
    [NSURLProtocol setProperty:@YES forKey:@"TRCSkip" inRequest:r];
    NSHTTPURLResponse *resp = nil;
    NSInteger code = 0;
    NSData *d = TRTLSAvailable() ? TRTLSSendRequest(r, &code) : nil;
    if (!d) d = [NSURLConnection sendSynchronousRequest:r returningResponse:&resp error:nil];
    id j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    if (![j isKindOfClass:[NSDictionary class]]) return nil;
    id nv = [j[@"responseContext"] isKindOfClass:[NSDictionary class]] ? j[@"responseContext"][@"visitorData"] : nil;
    if ([nv isKindOfClass:[NSString class]] && [nv length]) @synchronized ([NSNull class]) { if (![gTRCVisitor isEqualToString:nv]) { [gTRCVisitor release]; gTRCVisitor = [nv copy]; } }
    if ([endpoint isEqualToString:@"player"]) j = TRCOriginalAudio(j);
    return j;
}
static NSDictionary *TRCBotFallback(NSString *vid, NSString **uaOut) {
    @synchronized ([NSNull class]) { [gTRCVisitor release]; gTRCVisitor = nil; }
    TRCPickDevice();
    TRCBotCall(@"visitor_id", @{}, 1, @"www.youtube.com");
    BOOL have; @synchronized ([NSNull class]) { have = [gTRCVisitor length] > 0; }
    TRCLog(@"bot check: visitor id %@", have ? @"taken" : @"not given");
    for (NSString *host in @[ @"youtubei.googleapis.com", @"www.youtube.com" ]) {
        for (NSNumber *cn in @[ @3, @5, @101, @7 ]) {
            int c = [cn intValue];
            NSDictionary *j = TRCBotCall(@"player", @{ @"videoId": vid, @"contentCheckOk": @YES, @"racyCheckOk": @YES }, c, host);
            NSString *st = j[@"playabilityStatus"][@"status"];
            TRCLog(@"bot check fallback %@ client %d on %@: %@ (%@)", vid, c, host, st ?: @"no answer", j[@"playabilityStatus"][@"reason"] ?: @"-");
            if ([st isEqualToString:@"OK"] && (TRCPickMuxed(j) || [j[@"streamingData"][@"hlsManifestUrl"] length] || [j[@"streamingData"][@"adaptiveFormats"] count])) {
                if (uaOut) *uaOut = TRCBotClient(c)[@"ua"];
                if (c != 7) TRMuxRememberPlayer(vid, j, TRCBotClient(c)[@"ua"]);
                return j;
            }
        }
    }
    return nil;
}

// the tallest H.264 video the player lists (the qualities offered to the app), 0 when unknown
static int TRCMaxHeight(NSDictionary *j) {
    int m = 0;
    NSDictionary *sd = [j[@"streamingData"] isKindOfClass:[NSDictionary class]] ? j[@"streamingData"] : nil;
    for (NSString *k in @[ @"formats", @"adaptiveFormats" ]) {
        NSArray *a = [sd[k] isKindOfClass:[NSArray class]] ? sd[k] : nil;
        for (NSDictionary *f in a) if ([f isKindOfClass:[NSDictionary class]] && [[f[@"mimeType"] description] rangeOfString:@"avc1"].location != NSNotFound) m = MAX(m, MIN([f[@"height"] intValue], [f[@"width"] intValue] ?: 99999));
    }
    return m;
}
static NSDictionary *TRCWithMax(NSDictionary *o, NSDictionary *j) {
    int m = TRCMaxHeight(j);
    if (!m || !o) return o;
    NSMutableDictionary *r = [NSMutableDictionary dictionaryWithDictionary:o]; r[@"maxh"] = @(m); return r;
}
// the local streams ask here for a playable answer (the visionOS, Android VR and iOS players), kept for them
NSDictionary *TRCFindPlayer(NSString *vid) {
    for (YoutubeClientType *c in @[ [YoutubeClientType visionOSClient], [YoutubeClientType androidVrClient], [YoutubeClientType iosClient] ]) {
        NSDictionary *j = TRCPlayer(vid, c, c.name);
        if (!j || TRCRefused(j) || ![j[@"streamingData"][@"adaptiveFormats"] count]) continue;
        TRMuxRememberPlayer(vid, j, c.useragent);
        TRCLog(@"local stream %@: answer from %@", vid, c.name);
        return j;
    }
    return nil;
}
static NSDictionary *TRCStreamEntry(NSDictionary *f, NSString *ua, NSDictionary *j) {
    NSDictionary *vd = j[@"videoDetails"];
    return TRCWithMax(@{ @"url": f[@"url"], @"ua": ua ?: @"", @"length": @([f[@"contentLength"] longLongValue]),
                         @"title": vd[@"title"] ?: @"", @"author": vd[@"author"] ?: @"", @"seconds": @([vd[@"lengthSeconds"] longLongValue]),
                         @"views": @([vd[@"viewCount"] longLongValue]), @"keywords": vd[@"keywords"] ?: @[] }, j);
}
NSDictionary *TRCStreamFor(NSString *vid) {
    NSString *why = nil;
    NSString *st0 = [[NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/Preferences/dev.preloading.tubereplacer.preferences.plist"] objectForKey:@"StreamType"];
    if ([st0 isEqualToString:@"tubex"] || [st0 isEqualToString:@"visionos_tubex"]) {
        // TubeX's way: the iOS, Android, visionOS and TV players as freshly picked devices with a visitor id; all refused as a
        // bot: once more as other devices
        TRCPickDevice();
        for (int round = 0; round < 2; round++) {
            BOOL have; @synchronized ([NSNull class]) { have = [gTRCVisitor length] > 0; }
            if (round) {
                @synchronized ([NSNull class]) { [gTRCVisitor release]; gTRCVisitor = nil; }
                TRCPickDevice();
                have = NO;
            }
            if (!have) TRCBotCall(@"visitor_id", @{}, 1, @"www.youtube.com");
            if (round) TRCLog(@"stream %@ TubeX: refused as a bot, asking again as other devices", vid);
            BOOL allBot = YES;
            for (NSNumber *cn in @[ @5, @3, @101, @7 ]) {
                int c = [cn intValue];
                NSDictionary *j = TRCBotCall(@"player", @{ @"videoId": vid, @"contentCheckOk": @YES, @"racyCheckOk": @YES }, c, @"www.youtube.com");
                TRCLog(@"stream %@ TubeX client %d: %@ (%@)", vid, c, j[@"playabilityStatus"][@"status"] ?: @"no answer", j[@"playabilityStatus"][@"reason"] ?: @"-");
                if (j && !TRCRefused(j)) {
                    NSString *ua = TRCBotClient(c)[@"ua"];
                    if (c != 7) TRMuxRememberPlayer(vid, j, ua);
                    NSDictionary *f = c != 7 ? TRCPickMuxed(j) : nil; // the TV's links are ciphered
                    if (f) return TRCStreamEntry(f, ua, j);
                    NSString *hls = j[@"streamingData"][@"hlsManifestUrl"];
                    if ([hls isKindOfClass:[NSString class]] && [hls length] && [j[@"videoDetails"][@"isLive"] boolValue]) {
                        NSDictionary *vd = j[@"videoDetails"];
                        return @{ @"hls": hls, @"live": @YES, @"ua": ua ?: @"", @"title": vd[@"title"] ?: @"", @"author": vd[@"author"] ?: @"", @"seconds": @0,
                                  @"views": @([vd[@"viewCount"] longLongValue]), @"keywords": vd[@"keywords"] ?: @[] };
                    }
                }
                if (!TRCBotRefusal(j)) allBot = NO;
            }
            if (!allBot) break;
        }
    }
    for (YoutubeClientType *c in @[ [YoutubeClientType androidClient], [YoutubeClientType androidVrClient], [YoutubeClientType iosClient], [YoutubeClientType tvEmbeddedClient], [YoutubeClientType visionOSClient], [YoutubeClientType webMobileClient] ]) {
        NSDictionary *j = TRCPlayer(vid, c, c.name);
        NSDictionary *f = TRCPickMuxed(j);
        if (f) {
            NSDictionary *vd = j[@"videoDetails"];
            return TRCWithMax(@{ @"url": f[@"url"], @"ua": c.useragent ?: @"", @"length": @([f[@"contentLength"] longLongValue]),
                      @"title": vd[@"title"] ?: @"", @"author": vd[@"author"] ?: @"", @"seconds": @([vd[@"lengthSeconds"] longLongValue]),
                      @"views": @([vd[@"viewCount"] longLongValue]), @"keywords": vd[@"keywords"] ?: @[] }, j);
        }
        NSString *hls = j[@"streamingData"][@"hlsManifestUrl"];
        if ([hls isKindOfClass:[NSString class]] && [hls length]) {   // a live stream: iOS plays the HLS manifest itself
            NSDictionary *vd = j[@"videoDetails"];
            TRCLog(@"stream %@ via %@: live (hls)", vid, c.name);
            return @{ @"hls": hls, @"live": @YES, @"ua": c.useragent ?: @"", @"title": vd[@"title"] ?: @"", @"author": vd[@"author"] ?: @"", @"seconds": @0,
                      @"views": @([vd[@"viewCount"] longLongValue]), @"keywords": vd[@"keywords"] ?: @[] };
        }
        if (!why) why = j[@"playabilityStatus"][@"reason"];
        {
            // what the player gave us, to see why no plain stream was found (no itag 18, only SABR/adaptive, ciphered links ...)
            NSDictionary *sd = [j[@"streamingData"] isKindOfClass:[NSDictionary class]] ? j[@"streamingData"] : @{};
            NSArray *fm = [sd[@"formats"] isKindOfClass:[NSArray class]] ? sd[@"formats"] : @[], *ad = [sd[@"adaptiveFormats"] isKindOfClass:[NSArray class]] ? sd[@"adaptiveFormats"] : @[];
            NSUInteger fu = 0, fc = 0, au = 0; NSMutableArray *tags = [NSMutableArray array];
            for (NSDictionary *f in fm) if ([f isKindOfClass:[NSDictionary class]]) { if ([f[@"url"] length]) fu++; if (f[@"signatureCipher"] || f[@"cipher"]) fc++; [tags addObject:[NSString stringWithFormat:@"%@", f[@"itag"]]]; }
            for (NSDictionary *f in ad) if ([f isKindOfClass:[NSDictionary class]] && [f[@"url"] length]) au++;
            TRCLog(@"stream %@ via %@: %@ [formats=%lu(url %lu, cipher %lu, itags %@) adaptive=%lu(url %lu) hls=%@ dash=%@ sabr=%@]", vid, c.name,
                   j[@"playabilityStatus"][@"reason"] ?: j[@"playabilityStatus"][@"status"] ?: @"no formats",
                   (unsigned long)[fm count], (unsigned long)fu, (unsigned long)fc, [tags componentsJoinedByString:@"/"], (unsigned long)[ad count], (unsigned long)au,
                   [sd[@"hlsManifestUrl"] length] ? @"yes" : @"no", [sd[@"dashManifestUrl"] length] ? @"yes" : @"no", [sd[@"serverAbrStreamingUrl"] length] ? @"yes" : @"no");
        }
    }
    {
        NSString *ua = nil;
        NSDictionary *j = TRCBotFallback(vid, &ua);
        NSDictionary *f = TRCPickMuxed(j), *vd = j[@"videoDetails"];
        if (f) return TRCWithMax(@{ @"url": f[@"url"], @"ua": ua ?: @"", @"length": @([f[@"contentLength"] longLongValue]),
                         @"title": vd[@"title"] ?: @"", @"author": vd[@"author"] ?: @"", @"seconds": @([vd[@"lengthSeconds"] longLongValue]),
                         @"views": @([vd[@"viewCount"] longLongValue]), @"keywords": vd[@"keywords"] ?: @[] }, j);
        NSString *hls = j[@"streamingData"][@"hlsManifestUrl"];
        BOOL live = [vd[@"isLive"] boolValue] || ([vd[@"isLiveContent"] boolValue] && ![vd[@"lengthSeconds"] longLongValue]);
        if (j && !live) {
            // no plain file (YouTube now gives only separate video and audio): every quality as a local stream joined on this device
            TRCLog(@"stream %@: local streams up to %dp", vid, TRCMaxHeight(j));
            return TRCWithMax(@{ @"local": @YES, @"title": vd[@"title"] ?: @"", @"author": vd[@"author"] ?: @"", @"seconds": @([vd[@"lengthSeconds"] longLongValue]),
                                 @"views": @([vd[@"viewCount"] longLongValue]), @"keywords": vd[@"keywords"] ?: @[] }, j);
        }
        if ([hls length]) { // a live stream: the iOS client's own stream list (iOS plays it itself)
            NSMutableDictionary *o = [NSMutableDictionary dictionaryWithDictionary:@{ @"hls": hls, @"ua": ua ?: @"", @"title": vd[@"title"] ?: @"", @"author": vd[@"author"] ?: @"",
                @"seconds": @([vd[@"lengthSeconds"] longLongValue]), @"views": @([vd[@"viewCount"] longLongValue]), @"keywords": vd[@"keywords"] ?: @[] }];
            if (live) o[@"live"] = @YES;
            return o;
        }
    }
    return @{ @"error": why ?: @"No playable stream was found for this video." };
}

#pragma mark - comments

NSArray *TRCComments(NSString *vid, NSInteger start, NSInteger max, BOOL *hasMore) {
    static NSMutableDictionary *cache = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [[NSMutableDictionary alloc] init]; });
    NSArray *all = nil;
    @synchronized (cache) { all = cache[vid]; }
    if (!all) {
        YoutubeClientType *c = [YoutubeClientType webClient];
        NSDictionary *nj = TRCPost(@"next", [TRRequestBuilder nextBodyWithVideoId:vid client:c], c);
        __block NSString *tok = nil;
        NSMutableArray *dummy = [NSMutableArray array];
        // the comments section is the item section whose continuation sits beside sectionIdentifier "comment-item-section"
        void (^find)(id, int) = nil;
        __block void (^findRef)(id, int) = nil;
        find = ^(id n, int depth) {
            if (tok || depth > 30) return;
            if ([n isKindOfClass:[NSArray class]]) { for (id x in n) findRef(x, depth + 1); return; }
            if (![n isKindOfClass:[NSDictionary class]]) return;
            if ([n[@"sectionIdentifier"] isEqualToString:@"comment-item-section"]) {
                NSMutableArray *tmp = [NSMutableArray array]; NSString *t = nil;
                TRCCollect(n[@"contents"], @"any", tmp, &t, 0);
                if (t) { tok = t; return; }
            }
            for (id k in n) findRef(n[k], depth + 1);
        };
        findRef = find;
        find(nj, 0);
        (void)dummy;
        NSMutableArray *list = [NSMutableArray array];
        if (tok) {
            NSDictionary *cj = TRCPost(@"next", [TRRequestBuilder continueWithContext:tok client:c], c);
            for (NSDictionary *m in ([cj[@"frameworkUpdates"][@"entityBatchUpdate"][@"mutations"] isKindOfClass:[NSArray class]] ? cj[@"frameworkUpdates"][@"entityBatchUpdate"][@"mutations"] : @[])) {
                NSDictionary *p = m[@"payload"][@"commentEntityPayload"];
                if (![p isKindOfClass:[NSDictionary class]]) continue;
                NSString *text = TRCText(p[@"properties"][@"content"]);
                if (![text length]) continue;
                NSMutableDictionary *cm = [NSMutableDictionary dictionary];
                cm[@"vid"] = vid; cm[@"text"] = text;
                cm[@"author"] = p[@"author"][@"displayName"] ?: @"";
                cm[@"authorId"] = p[@"author"][@"channelId"] ?: @"";
                cm[@"cid"] = p[@"properties"][@"commentId"] ?: @"";
                NSDate *d = TRCRelativeDate(p[@"properties"][@"publishedTime"]); if (d) cm[@"published"] = d;
                [list addObject:cm];
            }
        }
        all = list;
        @synchronized (cache) { if ([cache count] > 20) [cache removeAllObjects]; cache[vid] = all; }
    }
    NSInteger from = MAX(start, 1) - 1;
    if (hasMore) *hasMore = NO;
    if (from >= (NSInteger)[all count]) return @[];
    return [all subarrayWithRange:NSMakeRange(from, MIN(max, (NSInteger)[all count] - from))];
}

#pragma mark - captions

NSArray *TRCCaptionTracks(NSString *vid) {
    YoutubeClientType *c = [YoutubeClientType webClient];
    NSDictionary *j = TRCPlayer(vid, c, @"web");
    NSArray *tr = j[@"captions"][@"playerCaptionsTracklistRenderer"][@"captionTracks"];
    NSMutableArray *o = [NSMutableArray array];
    for (NSDictionary *t in ([tr isKindOfClass:[NSArray class]] ? tr : @[])) {
        if (![t[@"baseUrl"] length]) continue;
        [o addObject:@{ @"lang": t[@"languageCode"] ?: @"en", @"name": TRCText(t[@"name"]) ?: @"", @"url": t[@"baseUrl"], @"kind": t[@"kind"] ?: @"" }];
    }
    return o;
}
