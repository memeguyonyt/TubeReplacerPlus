// trc_gdata.m - the old GData v2 YouTube API (gdata.youtube.com/feeds/api) as Atom / JSON / JSON-C / RSS, built from InnerTube
#import "trc.h"

static NSString *const kBase = @"https://gdata.youtube.com";

static NSDictionary *T(NSString *s) { return @{ @"$t": s ?: @"" }; }
static NSDictionary *TT(NSString *s) { return @{ @"$t": s ?: @"", @"type": @"text" }; }
static NSDictionary *TN(long long n) { return @{ @"$t": @(n) }; }
static NSString *Num(long long n) { return [NSString stringWithFormat:@"%lld", n]; }

#pragma mark - JSON tree -> Atom

static NSString *TRCXMLName(NSString *k) { return [k stringByReplacingOccurrencesOfString:@"$" withString:@":"]; }

static void TRCEmit(NSMutableString *o, NSString *tag, id node) {
    if ([node isKindOfClass:[NSArray class]]) { for (id e in node) TRCEmit(o, tag, e); return; }
    NSString *name = TRCXMLName(tag);
    if ([node isKindOfClass:[NSString class]] || [node isKindOfClass:[NSNumber class]]) {
        [o appendFormat:@"<%@>%@</%@>", name, TRCXMLEscape([node description]), name];
        return;
    }
    if (![node isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *d = node;
    NSMutableString *attrs = [NSMutableString string], *kids = [NSMutableString string];
    NSString *text = nil;
    for (NSString *k in [[d allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
        id v = d[k];
        if ([k isEqualToString:@"$t"]) { text = [v description]; continue; }
        if ([v isKindOfClass:[NSString class]] || [v isKindOfClass:[NSNumber class]]) {
            NSString *s = [v description];
            if ([v isKindOfClass:[NSNumber class]] && strcmp([v objCType], @encode(BOOL)) == 0 && ([v isEqual:@YES] || [v isEqual:@NO])) s = [v boolValue] ? @"true" : @"false";
            [attrs appendFormat:@" %@=\"%@\"", TRCXMLName(k), TRCXMLEscape(s)];
        } else TRCEmit(kids, k, v);
    }
    if (text) [o appendFormat:@"<%@%@>%@%@</%@>", name, attrs, TRCXMLEscape(text), kids, name];
    else if ([kids length]) [o appendFormat:@"<%@%@>%@</%@>", name, attrs, kids, name];
    else [o appendFormat:@"<%@%@/>", name, attrs];
}

#pragma mark - entries (GData v2 JSON shape)

static NSArray *TRCAccess(void) {
    NSMutableArray *a = [NSMutableArray array];
    for (NSArray *p in @[ @[@"comment", @"allowed"], @[@"commentVote", @"allowed"], @[@"videoRespond", @"denied"], @[@"rate", @"allowed"], @[@"embed", @"allowed"], @[@"list", @"allowed"], @[@"autoPlay", @"allowed"], @[@"syndicate", @"allowed"] ])
        [a addObject:@{ @"action": p[0], @"permission": p[1] }];
    return a;
}

static NSDictionary *TRCSubscriptionTree(NSDictionary *c);
static NSDictionary *TRCVideoTree(NSDictionary *v) {
    NSString *vid = v[@"id"] ?: @"", *aid = v[@"authorId"] ?: @"", *author = v[@"author"] ?: @"";
    NSString *title = v[@"title"] ?: @"", *desc = v[@"desc"] ?: @"";
    long long secs = [v[@"duration"] longLongValue], views = [v[@"views"] longLongValue];
    NSString *when = TRCISODate(v[@"published"]);
    NSString *route = TRCRouteURL(vid);
    NSString *cat = v[@"category"] ?: @"Entertainment";
    NSString *watch = [NSString stringWithFormat:@"https://www.youtube.com/watch?v=%@&feature=youtube_gdata", vid];
    NSString *flash = [NSString stringWithFormat:@"https://www.youtube.com/v/%@?version=3&f=videos&app=youtube_gdata", vid];
    NSMutableArray *content = [NSMutableArray array];
    [content addObject:@{ @"url": flash, @"type": @"application/x-shockwave-flash", @"medium": @"video", @"isDefault": @"true", @"expression": @"full", @"duration": Num(secs), @"yt$format": @5 }];
    if (route) {
        [content addObject:@{ @"url": route, @"type": @"video/mp4", @"medium": @"video", @"expression": @"full", @"duration": Num(secs), @"yt$format": @3 }];
        [content addObject:@{ @"url": route, @"type": @"video/mp4", @"medium": @"video", @"expression": @"full", @"duration": Num(secs), @"yt$format": @8 }];
        for (NSNumber *f in @[ @1, @2, @6, @9 ]) [content addObject:@{ @"url": route, @"type": @"video/mp4", @"medium": @"video", @"expression": @"full", @"duration": Num(secs), @"yt$format": f }];
    }
    NSMutableDictionary *media = [NSMutableDictionary dictionary];
    media[@"media$category"] = @[ @{ @"label": cat, @"scheme": @"http://gdata.youtube.com/schemas/2007/categories.cat", @"$t": cat } ];
    media[@"media$content"] = content;
    media[@"media$credit"] = @[ @{ @"role": @"uploader", @"scheme": @"urn:youtube", @"yt$display": author, @"$t": aid.length ? aid : author } ];
    media[@"media$description"] = @{ @"$t": desc, @"type": @"plain" };
    NSArray *kw = v[@"keywords"];
    media[@"media$keywords"] = [kw isKindOfClass:[NSArray class]] ? T([kw componentsJoinedByString:@", "]) : @{};
    media[@"media$player"] = @{ @"url": [NSString stringWithFormat:@"https://www.youtube.com/watch?v=%@&feature=youtube_gdata_player", vid] };
    media[@"media$thumbnail"] = @[
        @{ @"url": TRCThumb(vid, @"default"), @"height": @90, @"width": @120, @"yt$name": @"default" },
        @{ @"url": TRCThumb(vid, @"mqdefault"), @"height": @180, @"width": @320, @"yt$name": @"mqdefault" },
        @{ @"url": TRCThumb(vid, @"hqdefault"), @"height": @360, @"width": @480, @"yt$name": @"hqdefault" },
        @{ @"url": TRCThumb(vid, @"sddefault"), @"height": @480, @"width": @640, @"yt$name": @"sddefault" } ];
    media[@"media$title"] = @{ @"$t": title, @"type": @"plain" };
    media[@"yt$aspectRatio"] = T(@"widescreen");
    media[@"yt$duration"] = @{ @"seconds": Num(secs) };
    media[@"yt$uploaded"] = T(when);
    media[@"yt$uploaderId"] = T(aid);
    media[@"yt$videoid"] = T(vid);

    NSMutableDictionary *e = [NSMutableDictionary dictionary];
    e[@"id"] = T(v[@"position"] ? [NSString stringWithFormat:@"tag:youtube.com,2008:playlist:video:%@:%@", vid, v[@"position"]] : [@"tag:youtube.com,2008:video:" stringByAppendingString:vid]);
    e[@"published"] = T(when); e[@"updated"] = T(when);
    e[@"category"] = @[ @{ @"scheme": @"http://schemas.google.com/g/2005#kind", @"term": @"http://gdata.youtube.com/schemas/2007#video" },
                        @{ @"scheme": @"http://gdata.youtube.com/schemas/2007/categories.cat", @"term": cat, @"label": cat } ];
    e[@"title"] = TT(title);
    e[@"content"] = @{ @"type": route ? @"video/mp4" : @"application/x-shockwave-flash", @"src": route ?: flash };
    e[@"link"] = @[
        @{ @"rel": @"alternate", @"type": @"text/html", @"href": watch },
        @{ @"rel": @"http://gdata.youtube.com/schemas/2007#video.related", @"type": @"application/atom+xml", @"href": [NSString stringWithFormat:@"%@/feeds/api/videos/%@/related?v=2", kBase, vid] },
        @{ @"rel": @"http://gdata.youtube.com/schemas/2007#mobile", @"type": @"text/html", @"href": [NSString stringWithFormat:@"https://m.youtube.com/details?v=%@", vid] },
        @{ @"rel": @"http://gdata.youtube.com/schemas/2007#uploader", @"type": @"application/atom+xml", @"href": [NSString stringWithFormat:@"%@/feeds/api/users/%@?v=2", kBase, aid] },
        @{ @"rel": @"self", @"type": @"application/atom+xml", @"href": [NSString stringWithFormat:@"%@/feeds/api/videos/%@?v=2", kBase, vid] } ];
    e[@"author"] = @[ @{ @"name": T(author), @"uri": T([NSString stringWithFormat:@"%@/feeds/api/users/%@", kBase, aid]), @"yt$userId": T(aid) } ];
    e[@"yt$accessControl"] = TRCAccess();
    e[@"gd$comments"] = @{ @"gd$feedLink": @{ @"rel": @"http://gdata.youtube.com/schemas/2007#comments", @"href": [NSString stringWithFormat:@"%@/feeds/api/videos/%@/comments?v=2", kBase, vid], @"countHint": @0 } };
    e[@"yt$hd"] = @{};
    e[@"media$group"] = media;
    e[@"yt$statistics"] = @{ @"favoriteCount": @"0", @"viewCount": Num(views) };
    if (v[@"position"]) e[@"yt$position"] = TN([v[@"position"] longLongValue]);
    return e;
}

static NSDictionary *TRCPlaylistTree(NSDictionary *p) {
    NSString *pid = p[@"plid"] ?: @"", *title = p[@"title"] ?: @"", *author = p[@"author"] ?: @"";
    long long count = [p[@"count"] longLongValue];
    NSString *when = TRCISODate(nil);
    NSMutableDictionary *e = [NSMutableDictionary dictionary];
    e[@"id"] = T([@"tag:youtube.com,2008:playlist:" stringByAppendingString:pid]);
    e[@"published"] = T(when); e[@"updated"] = T(when);
    e[@"category"] = @[ @{ @"scheme": @"http://schemas.google.com/g/2005#kind", @"term": @"http://gdata.youtube.com/schemas/2007#playlistLink" } ];
    e[@"title"] = TT(title);
    e[@"summary"] = T([p[@"desc"] length] ? p[@"desc"] : (title.length ? title : @" "));   // some parsers (TBXML in Kids Russian) read the summary of every entry without a check
    e[@"content"] = @{ @"type": @"application/atom+xml;type=feed", @"src": [NSString stringWithFormat:@"%@/feeds/api/playlists/%@?v=2", kBase, pid] };
    e[@"link"] = @[
        @{ @"rel": @"alternate", @"type": @"text/html", @"href": [@"https://www.youtube.com/playlist?list=" stringByAppendingString:pid] },
        @{ @"rel": @"self", @"type": @"application/atom+xml", @"href": [NSString stringWithFormat:@"%@/feeds/api/users/default/playlists/%@?v=2", kBase, pid] } ];
    e[@"author"] = @[ @{ @"name": T(author), @"uri": T([kBase stringByAppendingString:@"/feeds/api/users/default"]) } ];
    e[@"yt$countHint"] = TN(count);
    e[@"yt$playlistId"] = T(pid);
    e[@"yt$private"] = @{};
    NSString *th = p[@"thumb"];
    if (![th length]) th = @"https://i.ytimg.com/vi/0/default.jpg";
    if ([th length]) e[@"media$group"] = @{ @"media$thumbnail": @[ @{ @"url": th, @"height": @90, @"width": @120, @"yt$name": @"default" }, @{ @"url": th, @"height": @360, @"width": @480, @"yt$name": @"hqdefault" } ] };
    return e;
}

static NSDictionary *TRCChannelTree(NSDictionary *c) {
    NSString *cid = c[@"cid"] ?: @"", *title = c[@"title"] ?: @"";
    NSString *when = TRCISODate(nil);
    NSMutableDictionary *e = [NSMutableDictionary dictionary];
    e[@"id"] = T([@"tag:youtube.com,2008:channel:" stringByAppendingString:cid]);
    e[@"published"] = T(when); e[@"updated"] = T(when);
    e[@"category"] = @[ @{ @"scheme": @"http://schemas.google.com/g/2005#kind", @"term": @"http://gdata.youtube.com/schemas/2007#channel" } ];
    e[@"title"] = TT(title);
    e[@"summary"] = T(c[@"desc"] ?: @"");
    e[@"link"] = @[ @{ @"rel": @"alternate", @"type": @"text/html", @"href": [@"https://www.youtube.com/channel/" stringByAppendingString:cid] },
                    @{ @"rel": @"self", @"type": @"application/atom+xml", @"href": [NSString stringWithFormat:@"%@/feeds/api/channels/%@?v=2", kBase, cid] } ];
    e[@"author"] = @[ @{ @"name": T(title), @"uri": T([NSString stringWithFormat:@"%@/feeds/api/users/%@", kBase, cid]), @"yt$userId": T(cid) } ];
    e[@"yt$channelId"] = T(cid);
    e[@"yt$channelStatistics"] = @{ @"subscriberCount": Num([c[@"subs"] longLongValue]), @"viewCount": @"0", @"videoCount": @"0" };
    e[@"gd$feedLink"] = @[ @{ @"rel": @"http://gdata.youtube.com/schemas/2007#user.uploads", @"href": [NSString stringWithFormat:@"%@/feeds/api/users/%@/uploads", kBase, cid], @"countHint": @0 } ];
    if ([c[@"thumb"] length]) e[@"media$thumbnail"] = @{ @"url": c[@"thumb"], @"height": @88, @"width": @88 };
    return e;
}

static NSDictionary *TRCUserTree(NSDictionary *c) {   // users/<name>
    NSMutableDictionary *e = [[TRCChannelTree(c) mutableCopy] autorelease];
    NSString *cid = c[@"cid"] ?: @"";
    e[@"id"] = T([@"tag:youtube.com,2008:user:" stringByAppendingString:cid]);
    e[@"category"] = @[ @{ @"scheme": @"http://schemas.google.com/g/2005#kind", @"term": @"http://gdata.youtube.com/schemas/2007#userProfile" } ];
    e[@"yt$username"] = @{ @"$t": c[@"title"] ?: cid, @"display": c[@"title"] ?: cid };
    e[@"yt$statistics"] = @{ @"subscriberCount": Num([c[@"subs"] longLongValue]), @"totalUploadViews": @"0", @"viewCount": @"0", @"lastWebAccess": TRCISODate([NSDate date]) };
    e[@"yt$googlePlusUserId"] = T(cid);
    return e;
}

static NSDictionary *TRCCommentTree(NSDictionary *c) {
    NSString *vid = c[@"vid"] ?: @"";
    NSString *when = TRCISODate(c[@"published"]);
    NSMutableDictionary *e = [NSMutableDictionary dictionary];
    e[@"id"] = T([NSString stringWithFormat:@"tag:youtube.com,2008:video:%@:comment:%@", vid, c[@"cid"] ?: @""]);
    e[@"published"] = T(when); e[@"updated"] = T(when);
    e[@"category"] = @[ @{ @"scheme": @"http://schemas.google.com/g/2005#kind", @"term": @"http://gdata.youtube.com/schemas/2007#comment" } ];
    e[@"title"] = TT([NSString stringWithFormat:@"Comment from %@", c[@"author"] ?: @""]);
    e[@"content"] = @{ @"$t": c[@"text"] ?: @"", @"type": @"text" };
    e[@"link"] = @[ @{ @"rel": @"related", @"type": @"application/atom+xml", @"href": [NSString stringWithFormat:@"%@/feeds/api/videos/%@?v=2", kBase, vid] },
                    @{ @"rel": @"alternate", @"type": @"text/html", @"href": [@"https://www.youtube.com/watch?v=" stringByAppendingString:vid] } ];
    e[@"author"] = @[ @{ @"name": T(c[@"author"] ?: @""), @"uri": T([NSString stringWithFormat:@"%@/feeds/api/users/%@", kBase, c[@"authorId"] ?: @""]), @"yt$userId": T(c[@"authorId"] ?: @"") } ];
    e[@"yt$channelId"] = T(c[@"authorId"] ?: @"");
    e[@"yt$replyCount"] = TN(0);
    e[@"yt$videoid"] = T(vid);
    return e;
}

#pragma mark - feed wrappers

static NSDictionary *TRCFeedTree(NSString *kind, NSString *title, NSString *selfPath, NSArray *entries, NSInteger start, NSInteger per, BOOL hasMore, NSString *query) {
    NSInteger total = start - 1 + (NSInteger)[entries count] + (hasMore ? 1000 : 0);
    NSMutableArray *links = [NSMutableArray array];
    [links addObject:@{ @"rel": @"http://schemas.google.com/g/2005#feed", @"type": @"application/atom+xml", @"href": [kBase stringByAppendingString:selfPath] }];
    NSString *sep = [selfPath rangeOfString:@"?"].location == NSNotFound ? @"?" : @"&";
    [links addObject:@{ @"rel": @"self", @"type": @"application/atom+xml", @"href": [NSString stringWithFormat:@"%@%@%@start-index=%ld&max-results=%ld&v=2", kBase, selfPath, sep, (long)start, (long)per] }];
    if (hasMore) [links addObject:@{ @"rel": @"next", @"type": @"application/atom+xml", @"href": [NSString stringWithFormat:@"%@%@%@start-index=%ld&max-results=%ld&v=2", kBase, selfPath, sep, (long)(start + per), (long)per] }];
    if (start > 1) [links addObject:@{ @"rel": @"previous", @"type": @"application/atom+xml", @"href": [NSString stringWithFormat:@"%@%@%@start-index=%ld&max-results=%ld&v=2", kBase, selfPath, sep, (long)MAX(1, start - per), (long)per] }];
    NSMutableDictionary *f = [NSMutableDictionary dictionary];
    f[@"xmlns"] = @"http://www.w3.org/2005/Atom";
    f[@"xmlns$openSearch"] = @"http://a9.com/-/spec/opensearch/1.1/";
    f[@"xmlns$media"] = @"http://search.yahoo.com/mrss/";
    f[@"xmlns$gd"] = @"http://schemas.google.com/g/2005";
    f[@"xmlns$yt"] = @"http://gdata.youtube.com/schemas/2007";
    f[@"id"] = T([kBase stringByAppendingString:selfPath]);
    f[@"updated"] = T(TRCISODate([NSDate date]));
    f[@"category"] = @[ @{ @"scheme": @"http://schemas.google.com/g/2005#kind", @"term": [@"http://gdata.youtube.com/schemas/2007#" stringByAppendingString:kind] } ];
    f[@"title"] = TT(title);
    f[@"logo"] = T(@"http://www.gstatic.com/youtube/img/logo.png");
    f[@"link"] = links;
    f[@"author"] = @[ @{ @"name": T(@"YouTube"), @"uri": T(@"https://www.youtube.com/") } ];
    f[@"generator"] = @{ @"$t": @"YouTube data API", @"version": @"2.1", @"uri": kBase };
    f[@"openSearch$totalResults"] = TN(total);
    f[@"openSearch$startIndex"] = TN(start);
    f[@"openSearch$itemsPerPage"] = TN([entries count]);
    if ([entries count]) f[@"entry"] = entries;
    return f;
}

#pragma mark - serializers

static NSDictionary *TRCReply(NSInteger status, NSString *type, NSData *body) { return @{ @"status": @(status), @"type": type, @"body": body ?: [NSData data] }; }

static NSDictionary *TRCError(NSInteger status, NSString *code, NSString *msg, NSString *alt) {
    if ([alt hasPrefix:@"json"]) {
        NSString *js = TRCJSONString(@{ @"apiVersion": @"2.1", @"error": @{ @"code": @(status), @"message": msg ?: code, @"errors": @[ @{ @"domain": @"GData", @"code": code, @"internalReason": msg ?: code } ] } });
        return TRCReply(status, @"application/json; charset=UTF-8", [js dataUsingEncoding:NSUTF8StringEncoding]);
    }
    NSString *x = [NSString stringWithFormat:@"<?xml version='1.0' encoding='UTF-8'?><errors xmlns='http://schemas.google.com/g/2005'><error><domain>GData</domain><code>%@</code><internalReason>%@</internalReason></error></errors>", TRCXMLEscape(code), TRCXMLEscape(msg ?: code)];
    return TRCReply(status, @"application/vnd.google.gdata.error+xml; charset=UTF-8", [x dataUsingEncoding:NSUTF8StringEncoding]);
}

static NSString *TRCAtomDoc(NSString *root, NSDictionary *tree) {
    NSMutableString *o = [NSMutableString stringWithString:@"<?xml version='1.0' encoding='UTF-8'?>"];
    TRCEmit(o, root, tree);
    return o;
}

// JSON-C view of an entry
static NSDictionary *TRCVideoC(NSDictionary *v) {
    NSString *vid = v[@"id"] ?: @"", *route = TRCRouteURL(vid);
    NSMutableDictionary *content = [NSMutableDictionary dictionaryWithObject:[NSString stringWithFormat:@"https://www.youtube.com/v/%@?version=3&f=videos&app=youtube_gdata", vid] forKey:@"5"];
    if (route) { content[@"3"] = route; content[@"8"] = route; }
    NSString *when = TRCISODate(v[@"published"]);
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"id"] = vid; d[@"uploaded"] = when; d[@"updated"] = when;
    d[@"uploader"] = v[@"authorId"] ?: v[@"author"] ?: @"";
    d[@"category"] = v[@"category"] ?: @"Entertainment";
    d[@"title"] = v[@"title"] ?: @""; d[@"description"] = v[@"desc"] ?: @"";
    d[@"thumbnail"] = @{ @"sqDefault": TRCThumb(vid, @"default"), @"hqDefault": TRCThumb(vid, @"hqdefault") };
    d[@"player"] = @{ @"default": [NSString stringWithFormat:@"https://www.youtube.com/watch?v=%@&feature=youtube_gdata_player", vid], @"mobile": [NSString stringWithFormat:@"https://m.youtube.com/details?v=%@", vid] };
    d[@"content"] = content;
    d[@"duration"] = @([v[@"duration"] longLongValue]);
    d[@"aspectRatio"] = @"widescreen";
    d[@"viewCount"] = @([v[@"views"] longLongValue]);
    d[@"favoriteCount"] = @0; d[@"commentCount"] = @0;
    d[@"accessControl"] = @{ @"comment": @"allowed", @"commentVote": @"allowed", @"videoRespond": @"denied", @"rate": @"allowed", @"embed": @"allowed", @"list": @"allowed", @"autoPlay": @"allowed", @"syndicate": @"allowed" };
    if (v[@"author"]) d[@"uploaderName"] = v[@"author"];
    return d;
}

static NSDictionary *TRCItemC(NSString *kind, NSDictionary *it) {
    if ([kind isEqualToString:@"video"]) {
        if (it[@"position"]) return @{ @"id": [NSString stringWithFormat:@"%@%@", it[@"id"], it[@"position"]], @"position": it[@"position"], @"author": it[@"author"] ?: @"", @"title": it[@"title"] ?: @"", @"description": it[@"desc"] ?: @"", @"video": TRCVideoC(it) };
        return TRCVideoC(it);
    }
    if ([kind isEqualToString:@"playlistLink"]) return @{ @"id": it[@"plid"] ?: @"", @"author": it[@"author"] ?: @"", @"title": it[@"title"] ?: @"", @"description": it[@"desc"] ?: @"", @"size": @([it[@"count"] longLongValue]), @"created": TRCISODate(nil), @"updated": TRCISODate(nil),
                                                           @"player": @{ @"default": [@"https://www.youtube.com/playlist?list=" stringByAppendingString:it[@"plid"] ?: @""] }, @"thumbnail": @{ @"sqDefault": it[@"thumb"] ?: @"", @"hqDefault": it[@"thumb"] ?: @"" } };
    if ([kind isEqualToString:@"comment"]) return @{ @"id": it[@"cid"] ?: @"", @"content": it[@"text"] ?: @"", @"author": it[@"author"] ?: @"", @"authorChannelId": it[@"authorId"] ?: @"", @"created": TRCISODate(it[@"published"]) };
    if ([kind isEqualToString:@"subscription"]) return @{ @"id": it[@"cid"] ?: @"", @"channel": it[@"cid"] ?: @"", @"title": it[@"title"] ?: @"", @"thumbnail": @{ @"default": it[@"thumb"] ?: @"" }, @"uploaderName": it[@"title"] ?: @"" };
    return @{ @"id": it[@"cid"] ?: @"", @"title": it[@"title"] ?: @"", @"thumbnail": @{ @"default": it[@"thumb"] ?: @"" } };
}

static NSDictionary *TRCRSSItem(NSDictionary *v) {
    NSString *vid = v[@"id"] ?: @"";
    NSMutableString *o = [NSMutableString string];
    [o appendFormat:@"<item><guid isPermaLink=\"false\">%@/feeds/api/videos/%@</guid>", kBase, vid];
    // RSS dates are RFC 822 ("Tue, 06 Dec 2011 19:00:00 +0000"), as gdata's RSS feeds sent them
    NSString *rfc = nil;
    @try {
        NSDate *pd = [v[@"published"] isKindOfClass:[NSDate class]] ? v[@"published"] : nil;
        if (!pd && [v[@"published"] isKindOfClass:[NSNumber class]]) pd = [NSDate dateWithTimeIntervalSince1970:[v[@"published"] doubleValue]];
        NSDateFormatter *df = [[[NSDateFormatter alloc] init] autorelease];
        [df setLocale:[[[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"] autorelease]];
        [df setTimeZone:[NSTimeZone timeZoneWithAbbreviation:@"GMT"]];
        [df setDateFormat:@"EEE, dd MMM yyyy HH:mm:ss Z"];
        rfc = [df stringFromDate:pd ?: [NSDate date]];
    } @catch (NSException *e) {}
    [o appendFormat:@"<pubDate>%@</pubDate><title>%@</title>", rfc ?: TRCISODate(v[@"published"]), TRCXMLEscape(v[@"title"])];
    [o appendFormat:@"<description>%@</description>", TRCXMLEscape(v[@"desc"])];
    [o appendFormat:@"<link>https://www.youtube.com/watch?v=%@&amp;feature=youtube_gdata</link>", vid];
    [o appendFormat:@"<author>%@</author>", TRCXMLEscape(v[@"author"])];
    [o appendFormat:@"<media:group><media:title type=\"plain\">%@</media:title><media:description type=\"plain\">%@</media:description>", TRCXMLEscape(v[@"title"]), TRCXMLEscape(v[@"desc"])];
    NSString *route = TRCRouteURL(vid);
    if (route) [o appendFormat:@"<media:content url=\"%@\" type=\"video/mp4\" medium=\"video\" expression=\"full\" duration=\"%@\" yt:format=\"3\"/>", TRCXMLEscape(route), Num([v[@"duration"] longLongValue])];
    [o appendFormat:@"<media:thumbnail url=\"%@\" height=\"90\" width=\"120\" yt:name=\"default\"/><media:thumbnail url=\"%@\" height=\"360\" width=\"480\" yt:name=\"hqdefault\"/>", TRCThumb(vid, @"default"), TRCThumb(vid, @"hqdefault")];
    [o appendFormat:@"<yt:duration seconds=\"%@\"/><yt:videoid>%@</yt:videoid></media:group>", Num([v[@"duration"] longLongValue]), vid];
    [o appendFormat:@"<yt:statistics favoriteCount=\"0\" viewCount=\"%@\"/></item>", Num([v[@"views"] longLongValue])];
    return @{ @"x": o };
}

// builds the HTTP reply for a list of items
static NSDictionary *TRCListReply(NSString *alt, NSString *kind, NSString *title, NSString *selfPath, NSArray *items, NSInteger start, NSInteger per, BOOL hasMore, NSString *query) {
    NSMutableArray *trees = [NSMutableArray array];
    for (NSDictionary *it in items) {
        if ([kind isEqualToString:@"video"]) [trees addObject:TRCVideoTree(it)];
        else if ([kind isEqualToString:@"playlistLink"]) [trees addObject:TRCPlaylistTree(it)];
        else if ([kind isEqualToString:@"comment"]) [trees addObject:TRCCommentTree(it)];
        else if ([kind isEqualToString:@"subscription"]) [trees addObject:TRCSubscriptionTree(it)];
        else [trees addObject:TRCChannelTree(it)];
    }
    NSString *schemaKind = [kind isEqualToString:@"playlistLink"] ? @"playlistLink" : kind;
    if ([alt isEqualToString:@"jsonc"]) {
        NSMutableArray *its = [NSMutableArray array];
        for (NSDictionary *it in items) [its addObject:TRCItemC(kind, it)];
        NSMutableDictionary *data = [NSMutableDictionary dictionaryWithDictionary:@{ @"updated": TRCISODate([NSDate date]), @"totalItems": @(start - 1 + (NSInteger)[items count] + (hasMore ? 1000 : 0)), @"startIndex": @(start), @"itemsPerPage": @(per), @"title": title }];
        if ([its count]) data[@"items"] = its;
        return TRCReply(200, @"application/json; charset=UTF-8", [TRCJSONString(@{ @"apiVersion": @"2.1", @"data": data }) dataUsingEncoding:NSUTF8StringEncoding]);
    }
    NSDictionary *feed = TRCFeedTree(schemaKind, title, selfPath, trees, start, per, hasMore, query);
    if ([alt isEqualToString:@"json"] || [alt isEqualToString:@"json-in-script"]) {
        NSString *js = TRCJSONString(@{ @"version": @"1.0", @"encoding": @"UTF-8", @"feed": feed });
        return TRCReply(200, @"application/json; charset=UTF-8", [js dataUsingEncoding:NSUTF8StringEncoding]);
    }
    if ([alt isEqualToString:@"rss"] && [kind isEqualToString:@"video"]) {
        NSMutableString *o = [NSMutableString stringWithFormat:@"<?xml version='1.0' encoding='UTF-8'?><rss version=\"2.0\" xmlns:media=\"http://search.yahoo.com/mrss/\" xmlns:yt=\"http://gdata.youtube.com/schemas/2007\" xmlns:gd=\"http://schemas.google.com/g/2005\" xmlns:openSearch=\"http://a9.com/-/spec/opensearch/1.1/\"><channel><title>%@</title><link>https://www.youtube.com/</link><description>%@</description>", TRCXMLEscape(title), TRCXMLEscape(title)];
        [o appendFormat:@"<openSearch:totalResults>%ld</openSearch:totalResults><openSearch:startIndex>%ld</openSearch:startIndex><openSearch:itemsPerPage>%lu</openSearch:itemsPerPage>", (long)(start - 1 + (NSInteger)[items count] + (hasMore ? 1000 : 0)), (long)start, (unsigned long)[items count]];
        for (NSDictionary *v in items) [o appendString:TRCRSSItem(v)[@"x"]];
        [o appendString:@"</channel></rss>"];
        return TRCReply(200, @"application/rss+xml; charset=UTF-8", [o dataUsingEncoding:NSUTF8StringEncoding]);
    }
    return TRCReply(200, @"application/atom+xml; charset=UTF-8", [TRCAtomDoc(@"feed", feed) dataUsingEncoding:NSUTF8StringEncoding]);
}

static NSDictionary *TRCEntryReply(NSString *alt, NSString *kind, NSDictionary *item) {
    NSDictionary *tree = [kind isEqualToString:@"video"] ? TRCVideoTree(item) : ([kind isEqualToString:@"user"] ? TRCUserTree(item) : TRCChannelTree(item));
    if ([alt isEqualToString:@"jsonc"]) {
        id d = [kind isEqualToString:@"video"] ? TRCVideoC(item) : @{ @"id": item[@"cid"] ?: @"", @"title": item[@"title"] ?: @"", @"thumbnail": @{ @"default": item[@"thumb"] ?: @"" } };
        return TRCReply(200, @"application/json; charset=UTF-8", [TRCJSONString(@{ @"apiVersion": @"2.1", @"data": d }) dataUsingEncoding:NSUTF8StringEncoding]);
    }
    NSMutableDictionary *t = [[tree mutableCopy] autorelease];
    t[@"xmlns"] = @"http://www.w3.org/2005/Atom"; t[@"xmlns$media"] = @"http://search.yahoo.com/mrss/";
    t[@"xmlns$gd"] = @"http://schemas.google.com/g/2005"; t[@"xmlns$yt"] = @"http://gdata.youtube.com/schemas/2007";
    if ([alt isEqualToString:@"json"] || [alt isEqualToString:@"json-in-script"])
        return TRCReply(200, @"application/json; charset=UTF-8", [TRCJSONString(@{ @"version": @"1.0", @"encoding": @"UTF-8", @"entry": t }) dataUsingEncoding:NSUTF8StringEncoding]);
    return TRCReply(200, @"application/atom+xml; charset=UTF-8", [TRCAtomDoc(@"entry", t) dataUsingEncoding:NSUTF8StringEncoding]);
}


static NSDictionary *TRCSubscriptionTree(NSDictionary *c) {
    NSMutableDictionary *e = [[TRCChannelTree(c) mutableCopy] autorelease];
    NSString *cid = c[@"cid"] ?: @"", *title = c[@"title"] ?: @"";
    e[@"id"] = T([@"tag:youtube.com,2008:user:default:subscription:" stringByAppendingString:cid]);
    e[@"category"] = @[ @{ @"scheme": @"http://schemas.google.com/g/2005#kind", @"term": @"http://gdata.youtube.com/schemas/2007#subscription" },
                        @{ @"scheme": @"http://gdata.youtube.com/schemas/2007/subscriptiontypes.cat", @"term": @"channel" } ];
    e[@"title"] = TT([@"Activity of: " stringByAppendingString:title]);
    e[@"yt$username"] = @{ @"$t": title, @"display": title };
    e[@"yt$countHint"] = TN(0);
    e[@"link"] = @[ @{ @"rel": @"self", @"type": @"application/atom+xml", @"href": [NSString stringWithFormat:@"%@/feeds/api/users/default/subscriptions/%@?v=2", kBase, cid] },
                    @{ @"rel": @"edit", @"type": @"application/atom+xml", @"href": [NSString stringWithFormat:@"%@/feeds/api/users/default/subscriptions/%@?v=2", kBase, cid] } ];
    return e;
}

static NSString *TRCFirstMatch(NSString *s, NSString *pat) {
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pat options:NSRegularExpressionCaseInsensitive error:nil];
    NSTextCheckingResult *m = [re firstMatchInString:s options:0 range:NSMakeRange(0, [s length])];
    return m && [m numberOfRanges] > 1 && [m rangeAtIndex:1].location != NSNotFound ? [s substringWithRange:[m rangeAtIndex:1]] : nil;
}

static NSString *TRCBodyVideoId(NSString *b, NSURL *url) {
    NSString *v = TRCFirstMatch(b, @"<id>(?:[^<]*:)?([A-Za-z0-9_-]{11})</id>") ?: TRCFirstMatch(b, @"\"(?:video[_]?id|id)\"\\s*:\\s*\"([A-Za-z0-9_-]{11})\"") ?: TRCFirstMatch(b, @"videos/([A-Za-z0-9_-]{11})") ?: TRCFirstMatch(b, @"videoId>([A-Za-z0-9_-]{11})<");
    return v ?: TRCQueryOf(url, nil)[@"video_id"];
}

static NSDictionary *TRCGDataWrite(NSURL *url, NSString *method, NSData *bodyData, NSArray *seg, NSString *alt) {
    NSString *b = bodyData ? [[[NSString alloc] initWithData:bodyData encoding:NSUTF8StringEncoding] autorelease] : @"";
    if (!b) b = @"";
    BOOL del = [method isEqualToString:@"DELETE"];
    NSString *top = seg[0], *sub = [seg count] > 1 ? seg[1] : nil, *what = [seg count] > 2 ? seg[2] : nil, *last = [seg count] > 3 ? seg[3] : nil;
    TRCLog(@"gdata write %@ %@ body=%@", method, [url absoluteString], [b length] > 300 ? [b substringToIndex:300] : b);
    BOOL ok = NO;
    NSDictionary *okReply = TRCReply(del ? 200 : 201, @"application/atom+xml; charset=UTF-8", [@"<?xml version='1.0' encoding='UTF-8'?><entry xmlns='http://www.w3.org/2005/Atom'/>" dataUsingEncoding:NSUTF8StringEncoding]);
    if ([top isEqualToString:@"videos"] && [sub length] && [what isEqualToString:@"ratings"]) {
        NSString *rt = del ? @"none" : (TRCFirstMatch(b, @"value=[\"'](like|dislike)[\"']") ?: TRCFirstMatch(b, @"\"rating\"\\s*:\\s*\"?(like|dislike|none)") ?: @"like");
        ok = TRCAuthRate(sub, rt);
        return ok ? okReply : TRCError(500, @"InternalError", @"Rating failed", alt);
    }
    if ([top isEqualToString:@"videos"] && [what isEqualToString:@"comments"]) return TRCError(403, @"InsufficientPermissions", @"Comments cannot be posted from here", alt);
    if ([top isEqualToString:@"users"] && [sub isEqualToString:@"default"] && [what isEqualToString:@"subscriptions"]) {
        if (del) { NSString *cid = last ?: nil; if ([cid length]) ok = TRCAuthSubscribe(cid, NO); return ok ? okReply : TRCError(404, @"ResourceNotFound", @"Subscription not found", alt); }
        NSString *cid = TRCFirstMatch(b, @"(UC[A-Za-z0-9_-]{22})");
        if (!cid) { NSString *un = TRCFirstMatch(b, @"<yt:username[^>]*>([^<]+)</yt:username>") ?: TRCFirstMatch(b, @"\"(?:username|id)\"\\s*:\\s*\"([^\"]+)\""); if ([un length]) cid = TRCResolveChannelId(un); }
        if (cid) ok = TRCAuthSubscribe(cid, YES);
        if (!ok) return TRCError(400, @"InvalidRequest", @"Channel not found", alt);
        NSDictionary *c = TRCChannelInfo(cid) ?: @{ @"cid": cid, @"title": cid };
        NSMutableDictionary *t = [[TRCSubscriptionTree(c) mutableCopy] autorelease];
        t[@"xmlns"] = @"http://www.w3.org/2005/Atom"; t[@"xmlns$media"] = @"http://search.yahoo.com/mrss/"; t[@"xmlns$gd"] = @"http://schemas.google.com/g/2005"; t[@"xmlns$yt"] = @"http://gdata.youtube.com/schemas/2007";
        return TRCReply(201, @"application/atom+xml; charset=UTF-8", [TRCAtomDoc(@"entry", t) dataUsingEncoding:NSUTF8StringEncoding]);
    }
    if ([top isEqualToString:@"users"] && [sub isEqualToString:@"default"] && ([what isEqualToString:@"watch_later"] || [what isEqualToString:@"favorites"])) {
        BOOL wl = [what isEqualToString:@"watch_later"];
        if (del) {
            NSString *v = [last length] >= 11 ? [last substringToIndex:11] : nil;
            if (v) ok = wl ? TRCAuthPlaylistEdit(@"WL", v, NO) : TRCAuthRate(v, @"none");
        } else {
            NSString *v = TRCBodyVideoId(b, url);
            if (v) ok = wl ? TRCAuthPlaylistEdit(@"WL", v, YES) : TRCAuthRate(v, @"like");
        }
        return ok ? okReply : TRCError(400, @"InvalidRequest", @"Video not found", alt);
    }
    if ([top isEqualToString:@"users"] && [sub isEqualToString:@"default"] && [what isEqualToString:@"playlists"]) {
        if (del && [seg count] > 3) { ok = TRCAuthPlaylistDelete(seg[3]); return ok ? okReply : TRCError(404, @"ResourceNotFound", @"Playlist not found", alt); }
        if (del) return TRCError(400, @"InvalidRequest", @"Missing playlist", alt);
        if ([seg count] > 3) {   // POST users/default/playlists/<id>: add a video
            NSString *v = TRCBodyVideoId(b, url);
            ok = v && TRCAuthPlaylistEdit(seg[3], v, YES);
            return ok ? okReply : TRCError(400, @"InvalidRequest", @"Video not found", alt);
        }
        NSString *title = TRCFirstMatch(b, @"<title[^>]*>([^<]*)</title>") ?: TRCFirstMatch(b, @"\"title\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\"") ?: @"New playlist";
        NSString *desc = TRCFirstMatch(b, @"<summary[^>]*>([^<]*)</summary>") ?: TRCFirstMatch(b, @"\"description\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\"");
        NSString *pid = TRCAuthPlaylistCreate(title, desc);
        if (!pid) return TRCError(500, @"InternalError", @"Could not create the playlist", alt);
        NSMutableDictionary *t = [[TRCPlaylistTree(@{ @"plid": pid, @"title": title, @"desc": desc ?: @"", @"count": @0, @"author": TRCAuthInfo()[@"name"] ?: @"" }) mutableCopy] autorelease];
        t[@"xmlns"] = @"http://www.w3.org/2005/Atom"; t[@"xmlns$media"] = @"http://search.yahoo.com/mrss/"; t[@"xmlns$gd"] = @"http://schemas.google.com/g/2005"; t[@"xmlns$yt"] = @"http://gdata.youtube.com/schemas/2007";
        return TRCReply(201, @"application/atom+xml; charset=UTF-8", [TRCAtomDoc(@"entry", t) dataUsingEncoding:NSUTF8StringEncoding]);
    }
    if ([top isEqualToString:@"playlists"] && [sub length]) {
        if (del && [what length]) { NSString *v = [what length] >= 11 ? [what substringToIndex:11] : nil; ok = v && TRCAuthPlaylistEdit(sub, v, NO); }
        else if (!del) { NSString *v = TRCBodyVideoId(b, url); ok = v && TRCAuthPlaylistEdit(sub, v, YES); }
        return ok ? okReply : TRCError(400, @"InvalidRequest", @"Could not change the playlist", alt);
    }
    return okReply;   // anything else (view counts, complaints, ...) is accepted and ignored
}

#pragma mark - routing

static int TRCOrder(NSString *o) { // -> TRRequestBuilder sortBy
    if ([o isEqualToString:@"published"] || [o isEqualToString:@"updated"]) return 2;
    if ([o isEqualToString:@"viewCount"]) return 3;
    if ([o isEqualToString:@"rating"]) return 1;
    return 0;
}

static NSDictionary *TRCHandleGDataInner(NSURL *url, NSString *method, NSData *body) {
    NSString *path = [url path] ?: @"";
    NSDictionary *q = TRCQueryOf(url, body);
    NSString *alt = q[@"alt"] ?: @"atom";
    NSInteger start = [q[@"start-index"] integerValue] ?: 1;
    NSInteger per = [q[@"max-results"] integerValue] ?: 25;
    if (per > 50) per = 50;
    TRCLog(@"gdata %@ %@", method, [url absoluteString]);
    if ([path hasPrefix:@"/schemas/"]) return TRCReply(200, @"application/atom+xml", [@"<?xml version='1.0' encoding='UTF-8'?><app:categories xmlns:app='http://www.w3.org/2007/app' xmlns:atom='http://www.w3.org/2005/Atom' fixed='no'/>" dataUsingEncoding:NSUTF8StringEncoding]);
    if (![path hasPrefix:@"/feeds/api/"] && ![path hasPrefix:@"/feeds/"] ) return TRCError(404, @"ResourceNotFound", @"Not found", alt);
    NSString *rest = [path hasPrefix:@"/feeds/api/"] ? [path substringFromIndex:11] : [path substringFromIndex:7];
    NSMutableArray *seg = [NSMutableArray arrayWithArray:[rest componentsSeparatedByString:@"/"]];
    while ([seg count] && ![[seg lastObject] length]) [seg removeLastObject];
    if ([seg count] > 1 && ([seg[0] isEqualToString:@"mobile"] || [seg[0] isEqualToString:@"base"])) [seg removeObjectAtIndex:0];   // feeds/mobile/videos, feeds/base/users/x/uploads (Ashens)
    if (![seg count]) return TRCError(404, @"ResourceNotFound", @"Not found", alt);
    BOOL write = ![method isEqualToString:@"GET"] && ![method isEqualToString:@"HEAD"];
    if (write) return TRCAuthHasAccount() ? TRCGDataWrite(url, method, body, seg, alt) : TRCError(401, @"InvalidToken", @"Sign in is not available", alt);
    BOOL more = NO;
    NSString *top = seg[0];

    if ([top isEqualToString:@"videos"]) {
        if ([seg count] == 1) {
            NSString *query = q[@"q"] ?: q[@"vq"] ?: @"";
            if ([q[@"author"] length]) query = [query length] ? [query stringByAppendingFormat:@" %@", q[@"author"]] : q[@"author"];
            if ([q[@"category"] length] && ![query length]) query = [q[@"category"] stringByReplacingOccurrencesOfString:@"," withString:@" "];
            if (![query length]) query = @"trending";
            NSString *aid = [q[@"author"] length] ? TRCResolveChannelId(q[@"author"]) : nil;
            NSArray *r = aid && ![q[@"q"] length] ? TRCChannelUploads(aid, start, per, &more) : TRCSearch(query, @"video", TRCOrder(q[@"orderby"]), start, per, &more);
            return TRCListReply(alt, @"video", [@"Videos matching: " stringByAppendingString:query], @"/feeds/api/videos", r, start, per, more, query);
        }
        NSString *vid = seg[1];
        if ([seg count] == 2) {
            NSDictionary *v = TRCVideoDetails(vid);
            if (!v) return TRCError(404, @"ResourceNotFound", @"Video not found", alt);
            if (v[@"unplayable"] && ![v[@"title"] length]) return TRCError(403, @"too_many_recent_calls", v[@"unplayable"], alt);
            return TRCEntryReply(alt, @"video", v);
        }
        NSString *sub = seg[2];
        if ([sub isEqualToString:@"related"]) {
            NSArray *r = TRCRelated(vid, start, per, &more);
            return TRCListReply(alt, @"video", @"Videos related to the video", [NSString stringWithFormat:@"/feeds/api/videos/%@/related", vid], r, start, per, more, nil);
        }
        if ([sub isEqualToString:@"comments"]) {
            NSArray *r = TRCComments(vid, start, per, &more);
            return TRCListReply(alt, @"comment", @"Comments", [NSString stringWithFormat:@"/feeds/api/videos/%@/comments", vid], r, start, per, more, nil);
        }
        // responses, ratings, complaints, captions ... : empty feeds
        return TRCListReply(alt, @"video", sub, [NSString stringWithFormat:@"/feeds/api/videos/%@/%@", vid, sub], @[], start, per, NO, nil);
    }
    if ([top isEqualToString:@"standardfeeds"] || [top isEqualToString:@"charts"]) {
        NSArray *r = TRCTrending(start, per, &more);
        NSString *name = [seg lastObject];
        return TRCListReply(alt, @"video", name, [@"/feeds/api/" stringByAppendingString:rest], r, start, per, more, nil);
    }
    if ([top isEqualToString:@"playlists"]) {
        if ([seg count] >= 2 && [seg[1] isEqualToString:@"snippets"]) {
            NSString *query = q[@"q"] ?: @"";
            NSArray *r = TRCSearch(query, @"playlist", 0, start, per, &more);
            return TRCListReply(alt, @"playlistLink", @"Playlists matching", @"/feeds/api/playlists/snippets", r, start, per, more, query);
        }
        if ([seg count] >= 2) {
            NSArray *r = TRCPlaylistVideos(seg[1], start, per, &more);
            return TRCListReply(alt, @"video", @"Playlist", [@"/feeds/api/playlists/" stringByAppendingString:seg[1]], r, start, per, more, nil);
        }
    }
    if ([top isEqualToString:@"channels"]) {
        if ([seg count] >= 2) {
            NSDictionary *c = TRCChannelInfo(seg[1]);
            return c ? TRCEntryReply(alt, @"channel", c) : TRCError(404, @"ResourceNotFound", @"Channel not found", alt);
        }
        NSArray *r = TRCSearch(q[@"q"] ?: @"", @"channel", 0, start, per, &more);
        return TRCListReply(alt, @"channel", @"Channels matching", @"/feeds/api/channels", r, start, per, more, nil);
    }
    if ([top isEqualToString:@"users"] && [seg count] >= 2) {
        NSString *user = seg[1];
        if ([user isEqualToString:@"default"] && TRCAuthHasAccount()) {
            NSString *own = TRCAuthChannelId();
            if ([seg count] == 2) {
                NSDictionary *c = own ? TRCChannelInfo(own) : nil;
                if (c) { NSMutableDictionary *m = [[c mutableCopy] autorelease]; NSString *em = TRCAuthInfo()[@"email"]; if ([em length]) m[@"title"] = [[em componentsSeparatedByString:@"@"] firstObject]; return TRCEntryReply(alt, @"user", m); }
                return TRCError(401, @"InvalidToken", @"Sign in failed", alt);
            }
            NSString *what = seg[2];
            if ([seg count] == 3 && ([what isEqualToString:@"contacts"] || [what isEqualToString:@"events"] || [what isEqualToString:@"inbox"] || [what isEqualToString:@"friends"]))
                return TRCListReply(alt, @"video", what, [@"/feeds/api/users/default/" stringByAppendingString:what], @[], start, per, NO, nil);
            NSString *kind = @"video";
            NSArray *r = TRCAuthFeed(what, start, per, &more, &kind);
            NSString *gk = [kind isEqualToString:@"playlist"] ? @"playlistLink" : kind;
            return TRCListReply(alt, gk, what, [@"/feeds/api/users/default/" stringByAppendingString:what], r, start, per, more, nil);
        }
        if ([user isEqualToString:@"default"]) {
            // the account feeds need a signed-in account
            if ([seg count] == 2) return TRCError(401, @"InvalidToken", @"Sign in is not available", alt);
            NSString *what = seg[2];
            BOOL pl = [what isEqualToString:@"playlists"];
            return TRCListReply(alt, pl ? @"playlistLink" : @"video", what, [@"/feeds/api/users/default/" stringByAppendingString:what], @[], start, per, NO, nil);
        }
        NSString *cid = TRCResolveChannelId(user);
        if (!cid) return TRCError(404, @"ResourceNotFound", @"User not found", alt);
        if ([seg count] == 2) {
            NSDictionary *c = TRCChannelInfo(cid);
            return c ? TRCEntryReply(alt, @"user", c) : TRCError(404, @"ResourceNotFound", @"User not found", alt);
        }
        NSString *what = seg[2];
        if ([what isEqualToString:@"uploads"]) {
            NSArray *r = TRCChannelUploads(cid, start, per, &more);
            return TRCListReply(alt, @"video", @"Uploads", [NSString stringWithFormat:@"/feeds/api/users/%@/uploads", user], r, start, per, more, nil);
        }
        if ([what isEqualToString:@"playlists"]) {
            NSArray *r = TRCChannelPlaylists(cid, start, per, &more);
            return TRCListReply(alt, @"playlistLink", @"Playlists", [NSString stringWithFormat:@"/feeds/api/users/%@/playlists", user], r, start, per, more, nil);
        }
        if ([what isEqualToString:@"favorites"] || [what isEqualToString:@"newsubscriptionvideos"] || [what isEqualToString:@"subscriptions"] || [what isEqualToString:@"contacts"] || [what isEqualToString:@"events"]) {
            return TRCListReply(alt, @"video", what, [NSString stringWithFormat:@"/feeds/api/users/%@/%@", user, what], @[], start, per, NO, nil);
        }
    }
    if ([top isEqualToString:@"events"]) return TRCListReply(alt, @"video", @"Activity", @"/feeds/api/events", @[], start, per, NO, nil);
    return TRCError(404, @"ResourceNotFound", @"Not found", alt);
}

// API version 1 (no v=2, the default for requests without a GData-Version) names entries by URL, not by tag:
NSDictionary *TRCHandleGData(NSURL *url, NSString *method, NSData *body) {
    NSDictionary *r = TRCHandleGDataInner(url, method, body);
    NSString *v = TRCQueryOf(url, nil)[@"v"];
    NSString *type = r[@"type"];
    if (r && (![v length] || [v integerValue] < 2) && [type rangeOfString:@"xml"].location != NSNotFound && [r[@"body"] length]) {
        NSString *s = [[[NSString alloc] initWithData:r[@"body"] encoding:NSUTF8StringEncoding] autorelease];
        s = [s stringByReplacingOccurrencesOfString:@"tag:youtube.com,2008:video:" withString:@"http://gdata.youtube.com/feeds/api/videos/"];
        NSMutableDictionary *m = [[r mutableCopy] autorelease];
        m[@"body"] = [s dataUsingEncoding:NSUTF8StringEncoding];
        return m;
    }
    return r;
}
