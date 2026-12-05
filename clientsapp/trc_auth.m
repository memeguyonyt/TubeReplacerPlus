// trc_auth.m - Google sign-in for the third party clients.
// The clients sign in with OAuth 2 (GTMOAuth2 / custom web views) against accounts.google.com and then call GData with a bearer
// token. That backend is gone, so: the sign-in page is Google's real web login, the token endpoints are answered here, and the
// account feeds / writes are done through InnerTube with the cookies captured from the web login.
#import "trc.h"
#import <CommonCrypto/CommonDigest.h>
#import "TRRequestBuilder.h"
#import "common/YoutubeClientType.h"

static NSString *const kAuthKey = @"TRCAuthAccount";
static NSMutableDictionary *gPending = nil;   // login id -> @{ redirect, state }
static NSMutableDictionary *gCodes = nil;     // code -> @{ redirect, state }
static int gGen = 0;
static NSTimeInterval gActiveAt = 0;
static NSString *gActive = nil;   // the login the web view is currently going through (a login page may drop our marker from the continue URL)

static NSString *TRCRand(int n) {
    static const char *a = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    NSMutableString *s = [NSMutableString string];
    for (int i = 0; i < n; i++) [s appendFormat:@"%c", a[arc4random() % 62]];
    return s;
}

static NSDictionary *TRCAcc(void) { return [[NSUserDefaults standardUserDefaults] dictionaryForKey:kAuthKey]; }
static void TRCSetAcc(NSDictionary *d) {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    if (d) [u setObject:d forKey:kAuthKey]; else [u removeObjectForKey:kAuthKey];
    [u synchronize];
}
BOOL TRCAuthHasAccount(void) { return [TRCAcc()[@"cookie"] length] > 0; }
NSDictionary *TRCAuthInfo(void) { return TRCAcc(); }

#pragma mark - thread flag + request signing

BOOL TRCAuthActive(void) { return [[NSThread currentThread] threadDictionary][@"TRCAuthed"] != nil; }
void TRCAuthSetActive(BOOL on) {
    NSMutableDictionary *d = [[NSThread currentThread] threadDictionary];
    if (on) d[@"TRCAuthed"] = @YES; else [d removeObjectForKey:@"TRCAuthed"];
}

static NSString *TRCSha1Hex(NSString *s) {
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char h[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1([d bytes], (CC_LONG)[d length], h);
    NSMutableString *o = [NSMutableString string];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) [o appendFormat:@"%02x", h[i]];
    return o;
}

static NSString *TRCCookieValue(NSString *cookie, NSString *name) {
    for (NSString *p in [cookie componentsSeparatedByString:@";"]) {
        NSString *t = [p stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSString *pre = [name stringByAppendingString:@"="];
        if ([t hasPrefix:pre]) return [t substringFromIndex:[pre length]];
    }
    return nil;
}

void TRCAuthApply(NSMutableURLRequest *r) {
    NSString *cookie = TRCAcc()[@"cookie"];
    if (![cookie length]) return;
    NSString *origin = @"https://www.youtube.com";
    long ts = (long)[[NSDate date] timeIntervalSince1970];
    NSMutableArray *auth = [NSMutableArray array];
    NSString *sap = TRCCookieValue(cookie, @"SAPISID");
    NSString *p1 = TRCCookieValue(cookie, @"__Secure-1PAPISID"), *p3 = TRCCookieValue(cookie, @"__Secure-3PAPISID");
    if (!sap) sap = p3 ?: p1;
    if (sap) [auth addObject:[NSString stringWithFormat:@"SAPISIDHASH %ld_%@", ts, TRCSha1Hex([NSString stringWithFormat:@"%ld %@ %@", ts, sap, origin])]];
    if (p1) [auth addObject:[NSString stringWithFormat:@"SAPISID1PHASH %ld_%@", ts, TRCSha1Hex([NSString stringWithFormat:@"%ld %@ %@", ts, p1, origin])]];
    if (p3) [auth addObject:[NSString stringWithFormat:@"SAPISID3PHASH %ld_%@", ts, TRCSha1Hex([NSString stringWithFormat:@"%ld %@ %@", ts, p3, origin])]];
    [r setHTTPShouldHandleCookies:NO];
    [r setValue:cookie forHTTPHeaderField:@"Cookie"];
    [r setValue:[auth componentsJoinedByString:@" "] forHTTPHeaderField:@"Authorization"];
    [r setValue:origin forHTTPHeaderField:@"Origin"];
    [r setValue:origin forHTTPHeaderField:@"X-Origin"];
    [r setValue:@"0" forHTTPHeaderField:@"X-Goog-AuthUser"];
}

// decide for an incoming request whether it is an account request
void TRCAuthPrepare(NSURLRequest *req) {
    BOOL on = NO;
    if (TRCAuthHasAccount()) {
        NSString *a = [req valueForHTTPHeaderField:@"Authorization"] ?: @"";
        NSString *u = [[req URL] absoluteString] ?: @"";
        on = [a rangeOfString:@"trc."].location != NSNotFound || [u rangeOfString:@"access_token=trc."].location != NSNotFound
          || [u rangeOfString:@"/users/default"].location != NSNotFound;
    }
    TRCAuthSetActive(on);
}

#pragma mark - authed InnerTube

static BOOL TRCOK(NSDictionary *j) { return [j isKindOfClass:[NSDictionary class]] && !j[@"error"]; }

static NSMutableDictionary *TRCBase(void) { return [TRRequestBuilder baseBodyWithClient:[YoutubeClientType webClient]]; }

static NSDictionary *TRCAuthedPost(NSString *ep, NSDictionary *body) {
    BOOL was = TRCAuthActive();
    TRCAuthSetActive(YES);
    NSDictionary *j = TRCPost(ep, [TRRequestBuilder serializeBody:body], [YoutubeClientType webClient]);
    TRCAuthSetActive(was);
    return j;
}

static void TRCDeepFind(id n, NSString *key, NSString *prefix, NSString **out, int depth) {
    if (*out || depth > 30) return;
    if ([n isKindOfClass:[NSArray class]]) { for (id x in n) TRCDeepFind(x, key, prefix, out, depth + 1); return; }
    if (![n isKindOfClass:[NSDictionary class]]) return;
    id v = n[key];
    if ([v isKindOfClass:[NSString class]] && [v hasPrefix:prefix]) { *out = v; return; }
    for (id k in n) TRCDeepFind(n[k], key, prefix, out, depth + 1);
}

NSString *TRCAuthChannelId(void) {
    NSString *c = TRCAcc()[@"channel"];
    if ([c length]) return c;
    NSDictionary *j = TRCAuthedPost(@"account/account_menu", TRCBase());
    NSString *cid = nil;
    TRCDeepFind(j, @"browseId", @"UC", &cid, 0);
    if (![cid length]) {
        j = TRCAuthedPost(@"browse", [NSMutableDictionary dictionaryWithDictionary:(id)[NSJSONSerialization JSONObjectWithData:[TRRequestBuilder browseBodyWithId:@"FEchannels" params:nil client:[YoutubeClientType webClient]] options:0 error:nil]]);
        TRCDeepFind(j, @"browseId", @"UC", &cid, 0);
    }
    if ([cid length]) { NSMutableDictionary *a = [[TRCAcc() mutableCopy] autorelease]; a[@"channel"] = cid; TRCSetAcc(a); }
    return cid;
}

BOOL TRCAuthSubscribe(NSString *cid, BOOL on) {
    NSMutableDictionary *b = TRCBase();
    b[@"channelIds"] = @[ cid ];
    NSDictionary *j = TRCAuthedPost(on ? @"subscription/subscribe" : @"subscription/unsubscribe", b);
    gGen++;
    return TRCOK(j);
}

BOOL TRCAuthRate(NSString *vid, NSString *rating) {
    NSMutableDictionary *b = TRCBase();
    b[@"target"] = @{ @"videoId": vid };
    NSString *ep = [rating isEqualToString:@"like"] ? @"like/like" : ([rating isEqualToString:@"dislike"] ? @"like/dislike" : @"like/removelike");
    NSDictionary *j = TRCAuthedPost(ep, b);
    gGen++;
    return TRCOK(j);
}

BOOL TRCAuthPlaylistEdit(NSString *pid, NSString *vid, BOOL add) {
    NSMutableDictionary *b = TRCBase();
    b[@"playlistId"] = pid;
    b[@"actions"] = @[ add ? @{ @"action": @"ACTION_ADD_VIDEO", @"addedVideoId": vid } : @{ @"action": @"ACTION_REMOVE_VIDEO_BY_VIDEO_ID", @"removedVideoId": vid } ];
    NSDictionary *j = TRCAuthedPost(@"browse/edit_playlist", b);
    gGen++;
    return TRCOK(j);
}

NSString *TRCAuthPlaylistCreate(NSString *title, NSString *desc) {
    NSMutableDictionary *b = TRCBase();
    b[@"title"] = title ?: @"New playlist";
    if ([desc length]) b[@"description"] = desc;
    b[@"privacyStatus"] = @"PRIVATE";
    NSDictionary *j = TRCAuthedPost(@"playlist/create", b);
    gGen++;
    return TRCOK(j) ? j[@"playlistId"] : nil;
}

BOOL TRCAuthPlaylistDelete(NSString *pid) {
    NSMutableDictionary *b = TRCBase();
    b[@"playlistId"] = pid;
    NSDictionary *j = TRCAuthedPost(@"playlist/delete", b);
    gGen++;
    return TRCOK(j);
}


static void TRCCollectGuide(id n, NSMutableArray *out, NSMutableSet *seen, int depth) {
    if (depth > 40) return;
    if ([n isKindOfClass:[NSArray class]]) { for (id x in n) TRCCollectGuide(x, out, seen, depth + 1); return; }
    if (![n isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *e = n[@"guideEntryRenderer"];
    if ([e isKindOfClass:[NSDictionary class]]) {
        NSString *bid = e[@"navigationEndpoint"][@"browseEndpoint"][@"browseId"];
        if ([bid hasPrefix:@"UC"] && ![seen containsObject:bid]) {
            [seen addObject:bid];
            id t = e[@"formattedTitle"];
            NSString *title = [t isKindOfClass:[NSDictionary class]] ? (t[@"simpleText"] ?: [[t[@"runs"] firstObject] objectForKey:@"text"]) : nil;
            NSArray *th = e[@"thumbnail"][@"thumbnails"];
            NSString *url = [th count] ? th[0][@"url"] : nil;
            if ([url hasPrefix:@"//"]) url = [@"https:" stringByAppendingString:url];
            NSMutableDictionary *c = [NSMutableDictionary dictionaryWithObject:bid forKey:@"cid"];
            c[@"title"] = title ?: @"";
            if ([url length]) c[@"thumb"] = url;
            [out addObject:c];
        }
    }
    for (id k in n) TRCCollectGuide(n[k], out, seen, depth + 1);
}

// account lists: kind comes back as the model kind (video / playlist / subscription)
NSArray *TRCAuthFeed(NSString *what, NSInteger start, NSInteger max, BOOL *more, NSString **kindOut) {
    YoutubeClientType *c = [YoutubeClientType webClient];
    NSString *bid = nil, *kind = @"video";
    if ([what isEqualToString:@"watch_later"]) bid = @"VLWL";
    else if ([what isEqualToString:@"favorites"] || [what isEqualToString:@"likes"]) bid = @"VLLL";
    else if ([what isEqualToString:@"watch_history"] || [what isEqualToString:@"history"]) bid = @"FEhistory";
    else if ([what isEqualToString:@"newsubscriptionvideos"]) bid = @"FEsubscriptions";
    else if ([what isEqualToString:@"recommendations"]) bid = @"FEwhat_to_watch";
    else if ([what isEqualToString:@"subscriptions"]) {
        // the guide lists the subscribed channels (the FEchannels page is a different layout that the list parser doesn't know)
        NSDictionary *j = TRCAuthedPost(@"guide", TRCBase());
        NSMutableArray *subs = [NSMutableArray array];
        NSMutableSet *seen = [NSMutableSet set];
        TRCCollectGuide(j, subs, seen, 0);
        TRCLog(@"guide: %lu subscriptions", (unsigned long)[subs count]);
        if (kindOut) *kindOut = @"subscription";
        if ([subs count]) {
            NSInteger from = MAX(0, start - 1), n = MIN((NSInteger)[subs count] - from, max);
            if (more) *more = from + n < (NSInteger)[subs count];
            return n > 0 ? [subs subarrayWithRange:NSMakeRange(from, n)] : @[];
        }
        bid = @"FEchannels"; kind = @"channel";
    }
    else if ([what isEqualToString:@"playlists"]) { bid = @"FEplaylist_aggregation"; kind = @"playlist"; }
    else if ([what isEqualToString:@"uploads"]) {
        NSString *cid = TRCAuthChannelId();
        if (kindOut) *kindOut = @"video";
        return cid ? TRCChannelUploads(cid, start, max, more) : @[];
    }
    if (!bid) { if (kindOut) *kindOut = @"video"; return @[]; }
    if (kindOut) *kindOut = [kind isEqualToString:@"channel"] ? @"subscription" : kind;
    BOOL was = TRCAuthActive();
    TRCAuthSetActive(YES);
    NSString *key = [NSString stringWithFormat:@"auth%d|%@", gGen, what];
    NSArray *r = TRCListItems(key, kind, start, max, more, @"browse", ^NSData *{ return [TRRequestBuilder browseBodyWithId:bid params:nil client:c]; }, c);
    TRCAuthSetActive(was);
    if (![r count] && start == 1 && [what isEqualToString:@"playlists"]) {
        NSString *cid = TRCAuthChannelId();
        if (cid) r = TRCChannelPlaylists(cid, start, max, more);
    }
    return r;
}

#pragma mark - web login handling

static NSDictionary *TRCRep(NSInteger status, NSString *type, NSString *body) {
    return @{ @"status": @(status), @"type": type, @"body": [body dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data] };
}
static NSDictionary *TRCRedirect(NSString *to) { return @{ @"status": @302, @"type": @"text/html", @"body": [NSData data], @"location": to }; }
static NSDictionary *TRCJSONRep(NSInteger status, id obj) { return TRCRep(status, @"application/json; charset=utf-8", TRCJSONString(obj)); }

static NSString *TRCCookieHeaderFrom(NSArray *jars) {
    NSMutableDictionary *byName = [NSMutableDictionary dictionary];
    NSMutableArray *order = [NSMutableArray array];
    NSHTTPCookieStorage *st = [NSHTTPCookieStorage sharedHTTPCookieStorage];
    for (NSString *u in jars)
        for (NSHTTPCookie *k in [st cookiesForURL:[NSURL URLWithString:u]]) {
            if (byName[[k name]]) continue;
            byName[[k name]] = [k value]; [order addObject:[k name]];
        }
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *n in order) [parts addObject:[NSString stringWithFormat:@"%@=%@", n, byName[n]]];
    return [parts componentsJoinedByString:@"; "];
}

static void TRCFetchProfile(NSString *cookie, NSMutableDictionary *acc) {
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://accounts.google.com/ListAccounts?gpsia=1&source=ChromiumBrowser&json=standard"] cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:15];
    [r setHTTPShouldHandleCookies:NO];
    [r setValue:cookie forHTTPHeaderField:@"Cookie"];
    [NSURLProtocol setProperty:@YES forKey:@"TRCSkip" inRequest:r];
    NSData *d = [NSURLConnection sendSynchronousRequest:r returningResponse:nil error:nil];
    id j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    if ([j isKindOfClass:[NSArray class]] && [j count] > 1 && [j[1] isKindOfClass:[NSArray class]] && [j[1] count]) {
        NSArray *a = j[1][0];
        if ([a count] > 3) { acc[@"name"] = [a[2] description]; acc[@"email"] = [a[3] description]; }
        if ([a count] > 4 && [a[4] isKindOfClass:[NSString class]]) acc[@"picture"] = a[4];
    }
}


// ListAccounts often comes back empty: read the name / e-mail from the account menu instead
static void TRCFindKey(id n, NSString *key, id *out, int depth) {
    if (*out || depth > 30) return;
    if ([n isKindOfClass:[NSArray class]]) { for (id x in n) TRCFindKey(x, key, out, depth + 1); return; }
    if (![n isKindOfClass:[NSDictionary class]]) return;
    if (n[key]) { *out = n[key]; return; }
    for (id k in n) TRCFindKey(n[k], key, out, depth + 1);
}
static NSString *TRCSimple(id t) {
    if ([t isKindOfClass:[NSString class]]) return t;
    if ([t isKindOfClass:[NSDictionary class]]) { if ([t[@"simpleText"] length]) return t[@"simpleText"]; NSMutableString *m = [NSMutableString string]; for (id r in t[@"runs"]) [m appendString:r[@"text"] ?: @""]; return m; }
    return nil;
}
static void TRCFetchMenuProfile(NSMutableDictionary *acc) {
    NSDictionary *j = TRCAuthedPost(@"account/account_menu", TRCBase());
    id h = nil;
    TRCFindKey(j, @"activeAccountHeaderRenderer", &h, 0);
    if (![h isKindOfClass:[NSDictionary class]]) { TRCLog(@"account menu without a header"); return; }
    NSString *n = TRCSimple(h[@"accountName"]), *e = TRCSimple(h[@"email"]);
    if ([n length]) acc[@"name"] = n;
    if ([e length]) acc[@"email"] = e;
    else if ([TRCSimple(h[@"channelHandle"]) length]) acc[@"email"] = [[TRCSimple(h[@"channelHandle"]) stringByReplacingOccurrencesOfString:@"@" withString:@""] stringByAppendingString:@"@youtube.com"];
    NSArray *th = h[@"accountPhoto"][@"thumbnails"];
    if ([th count] && [th[0][@"url"] length]) acc[@"picture"] = th[0][@"url"];
    TRCLog(@"account menu: %@ / %@", acc[@"name"], acc[@"email"]);
}

static NSDictionary *TRCLoginDone(NSString *loginId) {
    NSDictionary *p = gPending[loginId];
    TRCLog(@"login done for %@ (pending: %d)", loginId, p != nil);
    [gActive release]; gActive = nil;
    [[NSURLCache sharedURLCache] removeAllCachedResponses];   // cached "no channel" answers from before the sign-in
    NSString *cookie = TRCCookieHeaderFrom(@[ @"https://www.youtube.com/", @"https://accounts.google.com/", @"https://www.google.com/" ]);
    if (![TRCCookieValue(cookie, @"SID") length] && ![TRCCookieValue(cookie, @"SAPISID") length] && ![TRCCookieValue(cookie, @"__Secure-3PSID") length]) {
        TRCLog(@"login finished without account cookies");
        return TRCRep(200, @"text/html; charset=utf-8", @"<html><head><title>Denied error=access_denied</title></head><body>Sign in did not finish.</body></html>");
    }
    NSMutableDictionary *acc = [NSMutableDictionary dictionaryWithObject:cookie forKey:@"cookie"];
    TRCFetchProfile(cookie, acc);
    TRCSetAcc(acc);
    if (![acc[@"email"] length]) { TRCFetchMenuProfile(acc); TRCSetAcc(acc); }
    gGen++;
    TRCLog(@"signed in as %@", acc[@"email"] ?: @"(unknown)");
    NSString *code = [@"trc." stringByAppendingString:TRCRand(24)];
    @synchronized (gCodes) { gCodes[code] = p ?: @{}; }
    NSString *redirect = p[@"redirect"] ?: @"urn:ietf:wg:oauth:2.0:oob", *state = p[@"state"];
    if ([redirect hasPrefix:@"urn:ietf:wg:oauth:2.0:oob"]) {
        NSMutableString *u = [NSMutableString stringWithFormat:@"https://accounts.google.com/o/oauth2/approval?trc_code=%@", code];
        if ([state length]) [u appendFormat:@"&state=%@", TRCURLEncode(state)];
        return TRCRedirect(u);
    }
    NSMutableString *u = [NSMutableString stringWithString:redirect];
    [u appendString:[redirect rangeOfString:@"?"].location == NSNotFound ? @"?" : @"&"];
    [u appendFormat:@"code=%@", code];
    if ([state length]) [u appendFormat:@"&state=%@", TRCURLEncode(state)];
    return TRCRedirect(u);
}

static NSDictionary *TRCApproval(NSDictionary *q) {
    NSString *code = q[@"trc_code"] ?: @"", *state = q[@"state"];
    NSString *t = [state length] ? [NSString stringWithFormat:@"Success state=%@&amp;code=%@", TRCURLEncode(state), code] : [NSString stringWithFormat:@"Success code=%@", code];
    // older GTMOAuth2 versions read the code from a cookie instead of the title
    for (NSString *host in @[ @"accounts.google.com", @".google.com" ]) {
        NSHTTPCookie *c = [NSHTTPCookie cookieWithProperties:@{ NSHTTPCookieName: @"oauth_code", NSHTTPCookieValue: code, NSHTTPCookieDomain: host, NSHTTPCookiePath: @"/", NSHTTPCookieExpires: [NSDate dateWithTimeIntervalSinceNow:600] }];
        if (c) [[NSHTTPCookieStorage sharedHTTPCookieStorage] setCookie:c];
    }
    return TRCRep(200, @"text/html; charset=utf-8", [NSString stringWithFormat:@"<!DOCTYPE html><html><head><meta name=\"viewport\" content=\"width=device-width\"><title>%@</title></head><body style=\"font-family:sans-serif;text-align:center;margin-top:40px\"><p>Signed in. You can close this page.</p></body></html>", t]);
}

static NSDictionary *TRCTokenReply(NSDictionary *q) {
    NSString *grant = q[@"grant_type"] ?: @"";
    NSString *refresh = nil;
    if ([grant isEqualToString:@"authorization_code"]) {
        NSString *code = q[@"code"] ?: @"";
        BOOL ok;
        @synchronized (gCodes) { ok = [code hasPrefix:@"trc."] && TRCAuthHasAccount(); [gCodes removeObjectForKey:code]; }
        if (!ok) return TRCJSONRep(400, @{ @"error": @"invalid_grant", @"error_description": @"Bad Request" });
        refresh = [@"trc.r." stringByAppendingString:TRCRand(32)];
    } else if ([grant isEqualToString:@"refresh_token"]) {
        refresh = q[@"refresh_token"];
        if (![refresh hasPrefix:@"trc."] || !TRCAuthHasAccount()) return TRCJSONRep(400, @{ @"error": @"invalid_grant", @"error_description": @"Token has been expired or revoked." });
    } else return TRCJSONRep(400, @{ @"error": @"unsupported_grant_type" });
    NSMutableDictionary *o = [NSMutableDictionary dictionaryWithDictionary:@{ @"access_token": [@"trc.a." stringByAppendingString:TRCRand(40)], @"expires_in": @3599, @"token_type": @"Bearer", @"scope": @"https://www.googleapis.com/auth/youtube https://gdata.youtube.com https://www.googleapis.com/auth/userinfo.email https://www.googleapis.com/auth/userinfo.profile" }];
    if ([grant isEqualToString:@"authorization_code"]) o[@"refresh_token"] = refresh;
    return TRCJSONRep(200, o);
}

static NSDictionary *TRCUserInfo(BOOL v3) {
    NSDictionary *a = TRCAcc();
    if (a[@"cookie"] && ![a[@"email"] length]) { NSMutableDictionary *m = [[a mutableCopy] autorelease]; TRCFetchMenuProfile(m); if ([m[@"email"] length]) { TRCSetAcc(m); a = m; } }
    if (!a[@"cookie"]) return TRCJSONRep(401, @{ @"error": @{ @"code": @401, @"message": @"Invalid Credentials" } });
    NSString *name = a[@"name"] ?: @"YouTube user", *email = a[@"email"] ?: @"user@gmail.com";
    NSString *first = [[name componentsSeparatedByString:@" "] firstObject] ?: name;
    NSMutableDictionary *o = [NSMutableDictionary dictionary];
    o[@"id"] = o[@"sub"] = [NSString stringWithFormat:@"%lu", (unsigned long)[email hash]];
    o[@"email"] = email; o[@"verified_email"] = @YES; o[@"email_verified"] = @YES;
    o[@"name"] = name; o[@"given_name"] = first; o[@"locale"] = @"en";
    if (a[@"picture"]) o[@"picture"] = a[@"picture"];
    (void)v3;
    return TRCJSONRep(200, o);
}

BOOL TRCAuthOwns(NSURL *url) {
    NSString *host = [[url host] lowercaseString], *path = [url path] ?: @"";
    if ([host isEqualToString:@"accounts.google.com"])
        return ([path hasPrefix:@"/ServiceLogin"] && [[url query] rangeOfString:@"action_handle_signin"].location != NSNotFound)   // Tubex's second (cookie) login: we already hold the cookies
            || [path hasPrefix:@"/o/oauth2/auth"] || [path hasPrefix:@"/o/oauth2/v2/auth"] || [path hasPrefix:@"/o/oauth2/token"] || [path hasPrefix:@"/o/oauth2/revoke"]
            || ([path hasPrefix:@"/o/oauth2/approval"] && [url query] != nil && [[url query] rangeOfString:@"trc_code="].location != NSNotFound);
    if ([host isEqualToString:@"www.googleapis.com"] || [host isEqualToString:@"googleapis.com"] || [host isEqualToString:@"oauth2.googleapis.com"])
        return [path hasPrefix:@"/oauth2/"] || [path hasPrefix:@"/o/oauth2/"] || [path isEqualToString:@"/token"] || [path isEqualToString:@"/revoke"];
    if ([host isEqualToString:@"m.youtube.com"] || [host isEqualToString:@"www.youtube.com"] || [host isEqualToString:@"youtube.com"]) {
        NSString *q = [[url query] stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding] ?: [url query];
        NSString *full = [[url absoluteString] stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding] ?: [url absoluteString];
        if ([full rangeOfString:@"trc_oauth="].location != NSNotFound || (q && [q rangeOfString:@"trc_second="].location != NSNotFound)) return YES;
        // the sign-in redirect landed on YouTube's own page without our marker: the login is over, finish it here
        if (gActive && [NSDate timeIntervalSinceReferenceDate] - gActiveAt < 600 && ([host isEqualToString:@"m.youtube.com"] || [host isEqualToString:@"www.youtube.com"]) && ([path isEqualToString:@"/"] || [path length] == 0 || [path hasPrefix:@"/signin"] || [path hasPrefix:@"/feed"])) return YES;
        return NO;
    }
    return NO;
}

NSDictionary *TRCHandleAuth(NSURL *url, NSString *method, NSData *body) {
    if (!gPending) { gPending = [[NSMutableDictionary alloc] init]; gCodes = [[NSMutableDictionary alloc] init]; }
    NSString *host = [[url host] lowercaseString], *path = [url path] ?: @"";
    NSDictionary *q = TRCQueryOf(url, body);
    TRCLog(@"auth %@ %@", method, [url absoluteString]);
    if ([path hasPrefix:@"/ServiceLogin"]) return TRCRedirect(@"https://m.youtube.com/?trc_second=1");
    if ([host hasSuffix:@"youtube.com"] && [url query] != nil && [[url query] rangeOfString:@"trc_second="].location != NSNotFound)
        return TRCRep(200, @"text/html; charset=utf-8", @"<html><head><meta name=\"viewport\" content=\"width=device-width\"><title>YouTube</title></head><body></body></html>");
    if ([host isEqualToString:@"m.youtube.com"] || [host isEqualToString:@"www.youtube.com"] || [host isEqualToString:@"youtube.com"]) {
        NSString *full = [[url absoluteString] stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding] ?: [url absoluteString];
        NSString *lid = q[@"trc_oauth"];
        NSRange r = [full rangeOfString:@"trc_oauth="];
        if (![lid length] && r.location != NSNotFound) {
            NSString *t = [full substringFromIndex:r.location + r.length];
            NSRange e = [t rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"&#?/"]];
            lid = e.location == NSNotFound ? t : [t substringToIndex:e.location];
        }
        if (![gPending[lid] isKindOfClass:[NSDictionary class]]) lid = [[gActive copy] autorelease];
        return TRCLoginDone(lid);
    }
    if ([path hasPrefix:@"/o/oauth2/approval"]) return TRCApproval(q);
    if ([path hasPrefix:@"/o/oauth2/auth"] || [path hasPrefix:@"/o/oauth2/v2/auth"]) {
        NSString *lid = TRCRand(12);
        @synchronized (gPending) {
            gPending[lid] = @{ @"redirect": q[@"redirect_uri"] ?: @"urn:ietf:wg:oauth:2.0:oob", @"state": q[@"state"] ?: @"" };
            while ([gPending count] > 8) [gPending removeObjectForKey:[gPending allKeys][0]];
        }
        [gActive release]; gActive = [lid copy]; gActiveAt = [NSDate timeIntervalSinceReferenceDate];
        NSString *cont = [@"https://m.youtube.com/?trc_oauth=" stringByAppendingString:lid];
        return TRCRedirect([NSString stringWithFormat:@"https://accounts.google.com/ServiceLogin?service=youtube&uilel=3&continue=%@&app=m&hl=en&next=%%2F&flowName=WebLiteSignIn", TRCURLEncode(cont)]);
    }
    if ([path hasSuffix:@"/token"]) return TRCTokenReply(q);
    if ([path hasSuffix:@"/revoke"]) { return TRCJSONRep(200, @{}); }
    if ([path hasSuffix:@"/userinfo"]) return TRCUserInfo([path rangeOfString:@"v3"].location != NSNotFound);
    if ([path hasSuffix:@"/tokeninfo"]) return TRCJSONRep(200, @{ @"expires_in": @3000, @"scope": @"https://www.googleapis.com/auth/youtube", @"email": TRCAcc()[@"email"] ?: @"" });
    return TRCJSONRep(404, @{ @"error": @"not_found" });
}

void TRCAuthSignOut(void) { TRCSetAcc(nil); gGen++; }
