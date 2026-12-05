// trc_v3.m - the YouTube Data API v3 (REST and the JSON-RPC batch endpoint used by google-api-objc-client), built from InnerTube
#import "trc.h"

static NSDictionary *TRCThumbs(NSString *vid) {
    return @{ @"default": @{ @"url": TRCThumb(vid, @"default"), @"width": @120, @"height": @90 },
              @"medium": @{ @"url": TRCThumb(vid, @"mqdefault"), @"width": @320, @"height": @180 },
              @"high": @{ @"url": TRCThumb(vid, @"hqdefault"), @"width": @480, @"height": @360 },
              @"standard": @{ @"url": TRCThumb(vid, @"sddefault"), @"width": @640, @"height": @480 } };
}
static NSDictionary *TRCThumbsFor(NSString *u) {
    if (![u length]) return @{};
    NSDictionary *t = @{ @"url": u, @"width": @88, @"height": @88 };
    return @{ @"default": t, @"medium": t, @"high": t };
}

static NSMutableDictionary *TRCSnippet(NSDictionary *v) {
    NSMutableDictionary *s = [NSMutableDictionary dictionary];
    s[@"publishedAt"] = TRCISODate(v[@"published"]);
    s[@"channelId"] = v[@"authorId"] ?: @"";
    s[@"title"] = v[@"title"] ?: @"";
    s[@"description"] = v[@"desc"] ?: @"";
    s[@"thumbnails"] = TRCThumbs(v[@"id"] ?: @"");
    s[@"channelTitle"] = v[@"author"] ?: @"";
    s[@"liveBroadcastContent"] = @"none";
    return s;
}

static NSDictionary *TRCV3Video(NSDictionary *v) {
    NSMutableDictionary *sn = TRCSnippet(v);
    if ([v[@"keywords"] isKindOfClass:[NSArray class]]) sn[@"tags"] = v[@"keywords"];
    sn[@"categoryId"] = @"22";
    return @{ @"kind": @"youtube#video", @"etag": @"\"trc\"", @"id": v[@"id"] ?: @"", @"snippet": sn,
              @"contentDetails": @{ @"duration": TRCISODuration([v[@"duration"] integerValue]), @"dimension": @"2d", @"definition": @"hd", @"caption": @"false", @"licensedContent": @NO },
              @"status": @{ @"uploadStatus": @"processed", @"privacyStatus": @"public", @"embeddable": @YES, @"publicStatsViewable": @YES },
              @"statistics": @{ @"viewCount": [NSString stringWithFormat:@"%lld", [v[@"views"] longLongValue]], @"likeCount": @"0", @"dislikeCount": @"0", @"favoriteCount": @"0", @"commentCount": @"0" } };
}

static NSDictionary *TRCV3SearchItem(NSString *kind, NSDictionary *it) {
    if ([kind isEqualToString:@"playlist"]) {
        return @{ @"kind": @"youtube#searchResult", @"etag": @"\"trc\"", @"id": @{ @"kind": @"youtube#playlist", @"playlistId": it[@"plid"] ?: @"" },
                  @"snippet": @{ @"publishedAt": TRCISODate(nil), @"channelId": @"", @"title": it[@"title"] ?: @"", @"description": @"", @"thumbnails": TRCThumbsFor(it[@"thumb"]), @"channelTitle": it[@"author"] ?: @"" } };
    }
    if ([kind isEqualToString:@"channel"]) {
        return @{ @"kind": @"youtube#searchResult", @"etag": @"\"trc\"", @"id": @{ @"kind": @"youtube#channel", @"channelId": it[@"cid"] ?: @"" },
                  @"snippet": @{ @"publishedAt": TRCISODate(nil), @"channelId": it[@"cid"] ?: @"", @"title": it[@"title"] ?: @"", @"description": it[@"desc"] ?: @"", @"thumbnails": TRCThumbsFor(it[@"thumb"]), @"channelTitle": it[@"title"] ?: @"" } };
    }
    return @{ @"kind": @"youtube#searchResult", @"etag": @"\"trc\"", @"id": @{ @"kind": @"youtube#video", @"videoId": it[@"id"] ?: @"" }, @"snippet": TRCSnippet(it) };
}

static NSDictionary *TRCV3Channel(NSDictionary *c) {
    NSString *cid = c[@"cid"] ?: @"";
    NSString *uploads = ([cid hasPrefix:@"UC"] && [cid length] > 2) ? [@"UU" stringByAppendingString:[cid substringFromIndex:2]] : @"";
    return @{ @"kind": @"youtube#channel", @"etag": @"\"trc\"", @"id": cid,
              @"snippet": @{ @"title": c[@"title"] ?: @"", @"description": c[@"desc"] ?: @"", @"publishedAt": TRCISODate(nil), @"thumbnails": TRCThumbsFor(c[@"thumb"]) },
              @"status": @{ @"isLinked": @YES, @"privacyStatus": @"public", @"longUploadsStatus": @"longUploadsUnspecified" },
              @"brandingSettings": @{ @"channel": @{ @"title": c[@"title"] ?: @"" }, @"image": @{} },
              @"contentDetails": @{ @"relatedPlaylists": @{ @"uploads": uploads, @"favorites": @"", @"likes": @"", @"watchHistory": @"HL", @"watchLater": @"WL" } },
              @"statistics": @{ @"viewCount": @"0", @"commentCount": @"0", @"subscriberCount": [NSString stringWithFormat:@"%lld", [c[@"subs"] longLongValue]], @"hiddenSubscriberCount": @NO, @"videoCount": @"0" } };
}

static NSDictionary *TRCEnvelope(NSString *kind, NSArray *items, NSInteger offset, NSInteger per, BOOL more) {
    NSMutableDictionary *r = [NSMutableDictionary dictionary];
    r[@"kind"] = [NSString stringWithFormat:@"youtube#%@ListResponse", kind];
    r[@"etag"] = @"\"trc\"";
    if (more) r[@"nextPageToken"] = [NSString stringWithFormat:@"TRC%ld", (long)(offset + per)];
    if (offset > 0) r[@"prevPageToken"] = [NSString stringWithFormat:@"TRC%ld", (long)MAX(0, offset - per)];
    r[@"pageInfo"] = @{ @"totalResults": @(offset + (NSInteger)[items count] + (more ? 1000 : 0)), @"resultsPerPage": @(per) };
    r[@"items"] = items;
    return r;
}

static NSArray *TRCCategories(void) {
    NSArray *c = @[ @[@"1", @"Film & Animation"], @[@"2", @"Autos & Vehicles"], @[@"10", @"Music"], @[@"15", @"Pets & Animals"], @[@"17", @"Sports"], @[@"19", @"Travel & Events"], @[@"20", @"Gaming"],
                    @[@"22", @"People & Blogs"], @[@"23", @"Comedy"], @[@"24", @"Entertainment"], @[@"25", @"News & Politics"], @[@"26", @"Howto & Style"], @[@"27", @"Education"], @[@"28", @"Science & Technology"], @[@"29", @"Nonprofits & Activism"] ];
    NSMutableArray *o = [NSMutableArray array];
    for (NSArray *p in c) [o addObject:@{ @"kind": @"youtube#videoCategory", @"etag": @"\"trc\"", @"id": p[0], @"snippet": @{ @"title": p[1], @"assignable": @YES, @"channelId": @"UCBR8-60-B28hp2BmDPdntcQ" } }];
    return o;
}


// signed in writes: subscriptions, ratings, playlist edits
static id TRCV3Write(NSString *resource, NSString *verb, NSDictionary *p, int *code, NSString **msg) {
    if (!TRCAuthHasAccount()) { *code = 401; *msg = @"Sign in is not available."; return nil; }
    NSDictionary *res = [p[@"resource"] isKindOfClass:[NSDictionary class]] ? p[@"resource"] : @{};
    NSDictionary *sn = [res[@"snippet"] isKindOfClass:[NSDictionary class]] ? res[@"snippet"] : @{};
    NSDictionary *rid = [sn[@"resourceId"] isKindOfClass:[NSDictionary class]] ? sn[@"resourceId"] : @{};
    BOOL ok = NO;
    if ([resource isEqualToString:@"videos"] && [verb isEqualToString:@"rate"]) {
        ok = TRCAuthRate(p[@"id"] ?: @"", p[@"rating"] ?: @"none");
        return ok ? (id)@{} : nil;
    }
    if ([resource isEqualToString:@"subscriptions"] && [verb isEqualToString:@"insert"]) {
        NSString *cid = rid[@"channelId"] ?: @"";
        ok = [cid length] && TRCAuthSubscribe(cid, YES);
        if (ok) return @{ @"kind": @"youtube#subscription", @"etag": @"\"trc\"", @"id": cid, @"snippet": @{ @"resourceId": rid, @"title": @"" } };
    }
    if ([resource isEqualToString:@"subscriptions"] && [verb isEqualToString:@"delete"]) {
        ok = [p[@"id"] length] && TRCAuthSubscribe(p[@"id"], NO);
        if (ok) return @{};
    }
    if ([resource isEqualToString:@"playlistItems"] && [verb isEqualToString:@"insert"]) {
        NSString *pid = sn[@"playlistId"] ?: @"", *vid = rid[@"videoId"] ?: @"";
        ok = [pid length] && [vid length] && TRCAuthPlaylistEdit(pid, vid, YES);
        if (ok) return @{ @"kind": @"youtube#playlistItem", @"etag": @"\"trc\"", @"id": [NSString stringWithFormat:@"%@.%@", pid, vid], @"snippet": sn };
    }
    if ([resource isEqualToString:@"playlistItems"] && [verb isEqualToString:@"delete"]) {
        NSArray *a = [[p[@"id"] description] componentsSeparatedByString:@"."];
        ok = [a count] == 2 && TRCAuthPlaylistEdit(a[0], a[1], NO);
        if (ok) return @{};
    }
    if ([resource isEqualToString:@"playlists"] && [verb isEqualToString:@"insert"]) {
        NSString *pid = TRCAuthPlaylistCreate(sn[@"title"], sn[@"description"]);
        if ([pid length]) return @{ @"kind": @"youtube#playlist", @"etag": @"\"trc\"", @"id": pid, @"snippet": @{ @"title": sn[@"title"] ?: @"" } };
    }
    if ([resource isEqualToString:@"playlists"] && [verb isEqualToString:@"delete"]) {
        ok = [p[@"id"] length] && TRCAuthPlaylistDelete(p[@"id"]);
        if (ok) return @{};
    }
    *code = 400; *msg = @"Unsupported or failed request.";
    return nil;
}

// returns the response object; *code is set (and the return nil) for errors
static id TRCV3CallInner(NSString *resource, NSString *verb, NSDictionary *p, int *code, NSString **msg) {
    NSInteger per = [p[@"maxResults"] integerValue] ?: 5;
    if (per > 50) per = 50;
    NSString *pt = p[@"pageToken"];
    NSInteger offset = [pt hasPrefix:@"TRC"] ? [[pt substringFromIndex:3] integerValue] : 0;
    NSInteger start = offset + 1;
    BOOL more = NO;
    if (![verb isEqualToString:@"list"]) return TRCV3Write(resource, verb, p, code, msg);
    BOOL mine = [p[@"mine"] boolValue] || [p[@"home"] boolValue] || [[p[@"channelId"] description] isEqualToString:@"mine"];
    if (TRCAuthHasAccount() && [verb isEqualToString:@"list"]) {
        BOOL m2 = NO;
        if ([resource isEqualToString:@"channels"] && ([p[@"mine"] boolValue] || [p[@"managedByMe"] boolValue])) {
            NSString *own = TRCAuthChannelId();
            NSDictionary *c = own ? TRCChannelInfo(own) : nil;
            NSMutableArray *items = [NSMutableArray array];
            if (c) {
                NSMutableDictionary *d = [[TRCV3Channel(c) mutableCopy] autorelease];
                NSMutableDictionary *cd = [[d[@"contentDetails"] mutableCopy] autorelease];
                NSMutableDictionary *rp = [[cd[@"relatedPlaylists"] mutableCopy] autorelease];
                rp[@"likes"] = @"LL"; rp[@"favorites"] = @"LL"; rp[@"watchLater"] = @"WL"; rp[@"watchHistory"] = @"HL";
                cd[@"relatedPlaylists"] = rp; d[@"contentDetails"] = cd;
                [items addObject:d];
            }
            return TRCEnvelope(@"channel", items, 0, [items count] ?: 1, NO);
        }
        if ([resource isEqualToString:@"subscriptions"] && ([p[@"mine"] boolValue] || [p[@"home"] boolValue])) {
            NSString *kind = nil;
            NSArray *r = TRCAuthFeed(@"subscriptions", start, per, &more, &kind);
            NSString *own = TRCAuthChannelId() ?: @"";
            NSMutableArray *items = [NSMutableArray array];
            for (NSDictionary *c in r)
                [items addObject:@{ @"kind": @"youtube#subscription", @"etag": @"\"trc\"", @"id": c[@"cid"] ?: @"",
                                    @"snippet": @{ @"publishedAt": TRCISODate(nil), @"title": c[@"title"] ?: @"", @"description": c[@"desc"] ?: @"", @"channelId": own,
                                                   @"resourceId": @{ @"kind": @"youtube#channel", @"channelId": c[@"cid"] ?: @"" }, @"thumbnails": TRCThumbsFor(c[@"thumb"]) },
                                    @"contentDetails": @{ @"totalItemCount": @0, @"newItemCount": @0, @"activityType": @"all" } }];
            return TRCEnvelope(@"subscription", items, offset, per, more);
        }
        if ([resource isEqualToString:@"playlists"] && [p[@"mine"] boolValue]) {
            NSString *kind = nil;
            NSArray *r = TRCAuthFeed(@"playlists", start, per, &more, &kind);
            NSString *own = TRCAuthChannelId() ?: @"";
            NSMutableArray *items = [NSMutableArray array];
            for (NSDictionary *pl in r)
                [items addObject:@{ @"kind": @"youtube#playlist", @"etag": @"\"trc\"", @"id": pl[@"plid"] ?: @"",
                                    @"snippet": @{ @"publishedAt": TRCISODate(nil), @"channelId": own, @"title": pl[@"title"] ?: @"", @"description": @"", @"thumbnails": TRCThumbsFor(pl[@"thumb"]), @"channelTitle": pl[@"author"] ?: @"" },
                                    @"contentDetails": @{ @"itemCount": @([pl[@"count"] integerValue]) }, @"status": @{ @"privacyStatus": @"private" } }];
            return TRCEnvelope(@"playlist", items, offset, per, more);
        }
        if ([resource isEqualToString:@"activities"] && mine) {
            NSString *kind = nil;
            NSArray *r = TRCAuthFeed([p[@"home"] boolValue] ? @"recommendations" : @"newsubscriptionvideos", start, per, &more, &kind);
            NSMutableArray *items = [NSMutableArray array];
            for (NSDictionary *v in r) {
                if (![v[@"id"] length]) continue;
                NSMutableDictionary *sn = TRCSnippet(v);
                sn[@"type"] = @"upload";
                [items addObject:@{ @"kind": @"youtube#activity", @"etag": @"\"trc\"", @"id": v[@"id"], @"snippet": sn, @"contentDetails": @{ @"upload": @{ @"videoId": v[@"id"] } } }];
            }
            return TRCEnvelope(@"activity", items, offset, per, more);
        }
        if ([resource isEqualToString:@"playlistItems"]) {
            NSString *pid = [p[@"playlistId"] description];
            NSString *what = [pid isEqualToString:@"WL"] ? @"watch_later" : ([pid isEqualToString:@"LL"] || [pid isEqualToString:@"FL"] ? @"likes" : ([pid isEqualToString:@"HL"] ? @"watch_history" : nil));
            if (what) {
                NSString *kind = nil;
                NSArray *r = TRCAuthFeed(what, start, per, &more, &kind);
                NSMutableArray *items = [NSMutableArray array];
                NSInteger pos = 0;
                for (NSDictionary *v in r) {
                    if (![v[@"id"] length]) continue;
                    NSMutableDictionary *sn = TRCSnippet(v);
                    sn[@"playlistId"] = pid; sn[@"position"] = @(offset + pos++);
                    sn[@"resourceId"] = @{ @"kind": @"youtube#video", @"videoId": v[@"id"] };
                    [items addObject:@{ @"kind": @"youtube#playlistItem", @"etag": @"\"trc\"", @"id": [NSString stringWithFormat:@"%@.%@", pid, v[@"id"]], @"snippet": sn, @"contentDetails": @{ @"videoId": v[@"id"] } }];
                }
                return TRCEnvelope(@"playlistItem", items, offset, per, more);
            }
        }
        (void)m2;
    }

    if ([resource isEqualToString:@"search"]) {
        NSString *type = [[p[@"type"] description] length] ? [[p[@"type"] description] componentsSeparatedByString:@","][0] : @"video";
        NSString *q = p[@"q"] ?: @"";
        NSString *order = p[@"order"];
        int sort = [order isEqualToString:@"date"] ? 2 : ([order isEqualToString:@"viewCount"] ? 3 : ([order isEqualToString:@"rating"] ? 1 : 0));
        NSArray *r;
        if ([p[@"forMine"] boolValue] && TRCAuthHasAccount() && [type isEqualToString:@"video"]) { NSString *kind = nil; r = TRCAuthFeed(@"uploads", start, per, &more, &kind); }
        else if ([p[@"channelId"] length] && ![q length] && [type isEqualToString:@"video"]) r = TRCChannelUploads(p[@"channelId"], start, per, &more);
        else if ([p[@"relatedToVideoId"] length]) r = TRCRelated(p[@"relatedToVideoId"], start, per, &more);
        else r = TRCSearch([q length] ? q : @"trending", type, sort, start, per, &more);
        NSMutableArray *items = [NSMutableArray array];
        for (NSDictionary *it in r) [items addObject:TRCV3SearchItem(type, it)];
        return TRCEnvelope(@"search", items, offset, per, more);
    }
    if ([resource isEqualToString:@"videos"]) {
        NSMutableArray *items = [NSMutableArray array];
        if ([p[@"id"] length]) {
            NSArray *ids = [[p[@"id"] description] componentsSeparatedByString:@","];
            NSMutableArray *res = [NSMutableArray arrayWithCapacity:[ids count]];
            for (NSUInteger i = 0; i < [ids count]; i++) [res addObject:[NSNull null]];
            dispatch_apply([ids count], dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^(size_t i) {
                NSDictionary *v = TRCVideoDetails(ids[i]);
                if (v) @synchronized (res) { res[i] = v; }
            });
            for (id v in res) if (![v isKindOfClass:[NSNull class]]) [items addObject:TRCV3Video(v)];
            return TRCEnvelope(@"video", items, 0, [ids count], NO);
        }
        NSArray *r = TRCTrending(start, per, &more);
        for (NSDictionary *v in r) [items addObject:TRCV3Video(v)];
        return TRCEnvelope(@"video", items, offset, per, more);
    }
    if ([resource isEqualToString:@"playlistItems"]) {
        NSString *pid = p[@"playlistId"];
        if (![pid length]) { *code = 400; *msg = @"Required parameter: playlistId"; return nil; }
        NSArray *r = TRCPlaylistVideos(pid, start, per, &more);
        NSMutableArray *items = [NSMutableArray array];
        for (NSDictionary *v in r) {
            NSMutableDictionary *sn = TRCSnippet(v);
            sn[@"playlistId"] = pid; sn[@"position"] = @([v[@"position"] integerValue] - 1);
            sn[@"resourceId"] = @{ @"kind": @"youtube#video", @"videoId": v[@"id"] };
            [items addObject:@{ @"kind": @"youtube#playlistItem", @"etag": @"\"trc\"", @"id": [NSString stringWithFormat:@"%@.%@", pid, v[@"id"]], @"snippet": sn,
                                @"contentDetails": @{ @"videoId": v[@"id"] } }];
        }
        return TRCEnvelope(@"playlistItem", items, offset, per, more);
    }
    if ([resource isEqualToString:@"playlists"]) {
        NSString *cid = p[@"channelId"];
        NSMutableArray *items = [NSMutableArray array];
        if ([cid length]) {
            NSArray *r = TRCChannelPlaylists(cid, start, per, &more);
            for (NSDictionary *pl in r)
                [items addObject:@{ @"kind": @"youtube#playlist", @"etag": @"\"trc\"", @"id": pl[@"plid"] ?: @"",
                                    @"snippet": @{ @"publishedAt": TRCISODate(nil), @"channelId": cid, @"title": pl[@"title"] ?: @"", @"description": @"", @"thumbnails": TRCThumbsFor(pl[@"thumb"]), @"channelTitle": pl[@"author"] ?: @"" },
                                    @"contentDetails": @{ @"itemCount": @([pl[@"count"] integerValue]) }, @"status": @{ @"privacyStatus": @"public" } }];
        } else if ([p[@"id"] length]) {
            for (NSString *pid in [[p[@"id"] description] componentsSeparatedByString:@","]) {
                NSDictionary *own = @{ @"LL": @"Liked videos", @"WL": @"Watch later", @"HL": @"History", @"FL": @"Favorites" };
                NSArray *r = own[pid] ? @[] : TRCPlaylistVideos(pid, 1, 1, NULL);
                NSDictionary *f = [r firstObject];
                [items addObject:@{ @"kind": @"youtube#playlist", @"etag": @"\"trc\"", @"id": pid,
                                    @"snippet": @{ @"publishedAt": TRCISODate(nil), @"channelId": @"", @"title": own[pid] ?: @"Playlist", @"description": @"", @"thumbnails": f ? TRCThumbs(f[@"id"]) : @{}, @"channelTitle": @"" },
                                    @"contentDetails": @{ @"itemCount": @0 }, @"status": @{ @"privacyStatus": @"public" } }];
            }
        } else { *code = 401; *msg = @"Sign in is not available."; return nil; }
        return TRCEnvelope(@"playlist", items, offset, per, more);
    }
    if ([resource isEqualToString:@"channels"]) {
        NSMutableArray *items = [NSMutableArray array];
        NSString *key = p[@"id"] ?: p[@"forUsername"] ?: p[@"forHandle"];
        if (![key length]) { *code = 401; *msg = @"Sign in is not available."; return nil; }
        for (NSString *k in [[key description] componentsSeparatedByString:@","]) {
            NSString *cid = TRCResolveChannelId(k);
            NSDictionary *c = cid ? TRCChannelInfo(cid) : nil;
            if (c) [items addObject:TRCV3Channel(c)];
        }
        return TRCEnvelope(@"channel", items, 0, [items count] ?: 1, NO);
    }
    if ([resource isEqualToString:@"commentThreads"] || [resource isEqualToString:@"comments"]) {
        NSString *vid = p[@"videoId"];
        NSMutableArray *items = [NSMutableArray array];
        if ([vid length]) {
            for (NSDictionary *c in TRCComments(vid, start, per, &more)) {
                NSDictionary *sn = @{ @"authorDisplayName": c[@"author"] ?: @"", @"authorChannelId": @{ @"value": c[@"authorId"] ?: @"" }, @"videoId": vid, @"textDisplay": c[@"text"] ?: @"", @"textOriginal": c[@"text"] ?: @"",
                                      @"canRate": @YES, @"likeCount": @0, @"publishedAt": TRCISODate(c[@"published"]), @"updatedAt": TRCISODate(c[@"published"]) };
                [items addObject:@{ @"kind": @"youtube#commentThread", @"etag": @"\"trc\"", @"id": c[@"cid"] ?: @"", @"snippet": @{ @"videoId": vid, @"topLevelComment": @{ @"kind": @"youtube#comment", @"id": c[@"cid"] ?: @"", @"snippet": sn }, @"canReply": @YES, @"totalReplyCount": @0, @"isPublic": @YES } }];
            }
        }
        return TRCEnvelope(@"commentThread", items, offset, per, more);
    }
    if ([resource isEqualToString:@"videoCategories"]) return TRCEnvelope(@"videoCategory", TRCCategories(), 0, 50, NO);
    if ([resource isEqualToString:@"subscriptions"] || [resource isEqualToString:@"activities"] || [resource isEqualToString:@"guideCategories"] || [resource isEqualToString:@"i18nRegions"] || [resource isEqualToString:@"i18nLanguages"])
        return TRCEnvelope([resource isEqualToString:@"activities"] ? @"activity" : @"subscription", @[], 0, per, NO);
    *code = 404; *msg = @"Unsupported resource."; return nil;
}

static id TRCV3Call(NSString *resource, NSString *verb, NSDictionary *p, int *code, NSString **msg) {
    id r = TRCV3CallInner(resource, verb, p, code, msg);
    NSMutableArray *k = [NSMutableArray array];
    for (NSString *n in @[ @"mine", @"home", @"channelId", @"playlistId", @"id", @"forUsername", @"pageToken", @"part" ]) if (p[n]) [k addObject:[NSString stringWithFormat:@"%@=%@", n, p[n]]];
    TRCLog(@"v3 call %@.%@ %@ -> %@ (%lu items)", resource, verb, [k componentsJoinedByString:@" "], r ? @"ok" : [NSString stringWithFormat:@"%d %@", *code, *msg], (unsigned long)[[r objectForKey:@"items"] count]);
    return r;
}

static NSDictionary *TRCJSONReply(NSInteger status, id obj) {
    return @{ @"status": @(status), @"type": @"application/json; charset=UTF-8", @"body": [TRCJSONString(obj) dataUsingEncoding:NSUTF8StringEncoding] };
}

NSDictionary *TRCHandleV3(NSURL *url, NSString *method, NSData *body) {
    NSString *path = [url path] ?: @"";
    TRCLog(@"v3 %@ %@", method, [url absoluteString]);
    if ([path hasPrefix:@"/rpc"] || [path hasPrefix:@"/batch"]) {
        id j = [body length] ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
        BOOL isArray = [j isKindOfClass:[NSArray class]];
        NSArray *calls = isArray ? j : ([j isKindOfClass:[NSDictionary class]] ? @[ j ] : @[]);
        NSMutableArray *out = [NSMutableArray array];
        for (NSDictionary *c in calls) {
            NSString *m = c[@"method"] ?: @"";
            NSArray *parts = [m componentsSeparatedByString:@"."];
            id cid = c[@"id"] ?: @"gtl_1";
            if ([parts count] != 3 || ![parts[0] isEqualToString:@"youtube"]) { [out addObject:@{ @"id": cid, @"error": @{ @"code": @404, @"message": @"Unsupported method." } }]; continue; }
            int code = 0; NSString *msg = nil;
            id r = TRCV3Call(parts[1], parts[2], c[@"params"] ?: @{}, &code, &msg);
            [out addObject:r ? @{ @"id": cid, @"result": r } : @{ @"id": cid, @"error": @{ @"code": @(code), @"message": msg ?: @"Error" } }];
        }
        return TRCJSONReply(200, isArray ? out : ([out count] ? out[0] : @{}));
    }
    // REST: /youtube/v3/<resource>[/<verb>]
    NSArray *seg = [[path substringFromIndex:MIN((NSUInteger)12, [path length])] componentsSeparatedByString:@"/"];
    NSString *resource = [seg count] ? seg[0] : @"";
    NSDictionary *q = TRCQueryOf(url, body);
    int wcode = 0; NSString *wmsg = nil;
    if (![method isEqualToString:@"GET"] && ![method isEqualToString:@"HEAD"]) {
        NSMutableDictionary *p = [NSMutableDictionary dictionaryWithDictionary:q];
        id j = [body length] ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
        if ([j isKindOfClass:[NSDictionary class]]) p[@"resource"] = j;
        NSString *verb = [method isEqualToString:@"DELETE"] ? @"delete" : ([seg count] > 1 && [seg[1] length] ? seg[1] : @"insert");
        id r = TRCV3Write(resource, verb, p, &wcode, &wmsg);
        if (!r) return TRCJSONReply(wcode, @{ @"error": @{ @"code": @(wcode), @"message": wmsg ?: @"Error", @"errors": @[ @{ @"domain": @"global", @"reason": wcode == 401 ? @"authError" : @"badRequest", @"message": wmsg ?: @"Error" } ] } });
        return [(id)r count] ? TRCJSONReply(200, r) : @{ @"status": @204, @"type": @"application/json", @"body": [NSData data] };
    }
    if ([seg count] > 1 && [seg[1] length]) return TRCJSONReply(401, @{ @"error": @{ @"code": @401, @"message": @"Sign in is not available." } });
    int code = 0; NSString *msg = nil;
    id r = TRCV3Call(resource, @"list", q, &code, &msg);
    if (!r) return TRCJSONReply(code, @{ @"error": @{ @"code": @(code), @"message": msg ?: @"Error", @"errors": @[ @{ @"domain": @"global", @"reason": code == 401 ? @"authError" : @"badRequest", @"message": msg ?: @"Error" } ] } });
    return TRCJSONReply(200, r);
}
