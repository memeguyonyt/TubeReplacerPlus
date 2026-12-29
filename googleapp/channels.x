#import <objc/runtime.h>
// channels.x
// TubeReplacer
//
// Channel page request and parsing hooks

#include <Foundation/Foundation.h>
#include "appheaders.h"
#include "Translators/TRTranslators.h"
#include "general.h"
#import <objc/message.h>

#pragma mark - Request Building

%hook YTGDataRequest

+(id)requestForChannelWithID:(NSString*)channelId {
    return [self requestWithURLString:@"https://www.youtube.com/youtubei/v1/browse?prettyprint=false" 
                       authentication:nil 
                                 body:[TRRequestBuilder browseBodyWithId:channelId 
                                                                  params:@"EgZzaG9ydHPyBgUKA5oBAA%3D%3D" 
                                                                  client:[YoutubeClientType webMobileClient]]];
}

%end

%hook YTGDataRequestFactory

-(id)requestForChannelWithID:(NSString*)channelId {
    return [self requestWithURLString:@"https://www.youtube.com/youtubei/v1/browse?prettyprint=false" 
                       authentication:nil 
                                 body:[TRRequestBuilder browseBodyWithId:channelId 
                                                                  params:@"EgZzaG9ydHPyBgUKA5oBAA%3D%3D" 
                                                                  client:[YoutubeClientType webMobileClient]]];
}

%end

#pragma mark - Request Dispatch

extern void TRFetchChannelJSON(NSString *channelID, void (^cb)(NSDictionary *json));

%hook YTGDataService

-(void)makeChannelRequestWithID:(NSString*)channelId responseBlock:(id)responseBlock errorBlock:(id)errorBlock {
    id cache = [[self channelCache] objectForKey:channelId];
    if (cache) {
        if (cache == [NSNull null]) {
            cache = nil;
        }
        [self performResponseBlock:responseBlock response:cache];
    } else {
        NSLog(@"Channel cache miss!");
        if (NSClassFromString(@"YTPBActivityListResponse")) {
            // 2.3.x: fetch through the bridge (the app's own GData path never gets an answer)
            id rb = [[responseBlock copy] autorelease], eb = [[errorBlock copy] autorelease];
            TRFetchChannelJSON(channelId, ^(NSDictionary *json) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    id channel = nil;
                    @try {
                        if (json) {
                            TRChannelTranslator *tr = [[[TRChannelTranslator alloc] init] autorelease];
                            NSError *te = nil;
                            channel = [tr translateJSON:json error:&te];
                        }
                        if (channel) {
                            [[self channelCache] setValue:@100000 forKey:@"countLimit"];
                            [self cacheChannel:channel];
                            [self performResponseBlock:rb response:channel];
                            return;
                        }
                    } @catch (NSException *e) { NSLog(@"[TubeReplacer] channel %@ failed: %@", channelId, e); }
                    if (eb) ((void (^)(id))eb)([NSError errorWithDomain:@"TubeReplacer" code:310 userInfo:nil]);
                });
            });
            return;
        }
        id url = nil;
        if ([version() isEqualToString:@"1.0.0"] || [version() isEqualToString:@"1.0.1"]) {
            url = [%c(YTGDataRequest) requestForChannelWithID:channelId];
            
        } else {
            url = [(YTGDataRequestFactory*)[self valueForKey:l(@"GDataRequestFactory")] requestForChannelWithID:channelId];
        }
        [self makePOSTRequest:url 
                    withParser:[self valueForKey:l(@"channelParser")] 
                    responseBlock:responseBlock 
                    errorBlock:errorBlock];
    }
}

%end

#pragma mark - Channel Banner (2.0 - 2.3)

extern void TRFetchChannelBanner(NSString *channelID, void (^cb)(NSURL *url));
static BOOL TRIs2xApp(void) { NSString *v = version(); return [v hasPrefix:@"2.0."] || [v hasPrefix:@"2.1."] || [v hasPrefix:@"2.2."] || [v hasPrefix:@"2.3."]; }

%hook YTGDataService
// the channel page's banner comes from the GData branding feed (gone): answer it with the banner of the web channel page
-(void)makeBrandingRequestWithChannelID:(NSString *)channelId responseBlock:(id)responseBlock errorBlock:(id)errorBlock {
    if (!TRIs2xApp() || ![channelId length]) { %orig; return; }
    id rb = [[responseBlock copy] autorelease], eb = [[errorBlock copy] autorelease];
    TRFetchChannelBanner(channelId, ^(NSURL *url) {
        dispatch_async(dispatch_get_main_queue(), ^{
            id branding = nil;
            @try {
                Class bc = NSClassFromString(@"YTBranding");
                if (url && [bc instancesRespondToSelector:@selector(initWithChannelBannerURL:)]) // 2.3.x
                    branding = [[[bc alloc] performSelector:@selector(initWithChannelBannerURL:) withObject:url] autorelease];
                else if (url && [bc instancesRespondToSelector:@selector(initWithWatermarkURL:bannerURL:bannerTargetURL:channelBannerURL:featuredPlaylistID:)]) // 2.0 - 2.2
                    branding = [((id (*)(id, SEL, id, id, id, id, id))objc_msgSend)([bc alloc], @selector(initWithWatermarkURL:bannerURL:bannerTargetURL:channelBannerURL:featuredPlaylistID:), nil, nil, nil, url, nil) autorelease];
            } @catch (NSException *e) { NSLog(@"[TubeReplacer] channel banner: %@", e); }
            if (branding) { [self performResponseBlock:rb response:branding]; return; }
            if (eb) ((void (^)(id))eb)([NSError errorWithDomain:@"TubeReplacer" code:404 userInfo:nil]);
        });
    });
}
%end

%hook YTImageService
// 2.x: the banner image (a yt3 "fcrop64" link): the app's image loader fails on it (the header then hides the banner), so it is
// loaded here and handed to the app's own response block
-(void)makeImageRequestWithURL:(NSURL *)url responseBlock:(id)responseBlock errorBlock:(id)errorBlock {
    NSString *u = [url isKindOfClass:[NSURL class]] ? [url absoluteString] : nil;
    if (!TRIs2xApp() || [u rangeOfString:@"fcrop64="].location == NSNotFound) { %orig; return; }
    void (^rb)(id, BOOL) = [[responseBlock copy] autorelease];
    void (^eb)(NSError *) = [[errorBlock copy] autorelease];
    NSMutableURLRequest *rq = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReturnCacheDataElseLoad timeoutInterval:15];
    [rq setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 6_1 like Mac OS X)" forHTTPHeaderField:@"User-Agent"];
    [NSURLConnection sendAsynchronousRequest:rq queue:[NSOperationQueue mainQueue] completionHandler:^(NSURLResponse *resp, NSData *d, NSError *err) {
        UIImage *img = [d length] ? [UIImage imageWithData:d] : nil;
        NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? [(NSHTTPURLResponse *)resp statusCode] : 0;
        NSLog(@"[TubeReplacer] channel banner image: http=%ld %lu bytes %@ err=%@", (long)code, (unsigned long)[d length], img ? NSStringFromCGSize(img.size) : @"(not an image)", err);
        // the 2.x header draws the banner at about 3.64:1 and stretches whatever it gets: hand it a centre crop of that shape
        // (a full 16:9 banner: its centre safe area, 1546x423 of 2560x1440)
        if (img && img.size.width > 0 && img.size.height > 0) @try {
            CGFloat W = img.size.width * img.scale, H = img.size.height * img.scale, want = 640.0 / 176.0;
            CGRect cr;
            if (W / H < 2.5) { CGFloat cw = W * 1546.0 / 2560.0, ch = H * 423.0 / 1440.0; cr = CGRectMake((W - cw) / 2, (H - ch) / 2, cw, ch); }
            else if (W / H > want) { CGFloat cw = H * want; cr = CGRectMake((W - cw) / 2, 0, cw, H); }
            else { CGFloat ch = W / want; cr = CGRectMake(0, (H - ch) / 2, W, ch); }
            CGImageRef ci = CGImageCreateWithImageInRect(img.CGImage, CGRectIntegral(cr));
            if (ci) { UIImage *c2 = [UIImage imageWithCGImage:ci scale:img.scale orientation:img.imageOrientation]; CGImageRelease(ci);
                NSLog(@"[TubeReplacer] channel banner image: cropped %@ -> %@", NSStringFromCGSize(img.size), NSStringFromCGSize(c2.size)); img = c2; }
        } @catch (NSException *e) {}
        if (img && rb) rb(img, NO);
        else if (eb) eb(err ?: [NSError errorWithDomain:@"TubeReplacer" code:code userInfo:nil]);
    }];
}
%end

#pragma mark - 2.x video cell action (three dots) button

// 2.x: the ⋮ button on video cells is a small image button that the metadata view and the cell's own tap mostly win over.
// Any touch within 22 pt of the button goes to the button.
static UIView *TRActionButtonHit(UIView *cell, CGPoint p, UIEvent *ev) {
    @try {
        Ivar iv = class_getInstanceVariable([cell class], "_actionButton");
        UIButton *b = iv ? object_getIvar(cell, iv) : nil;
        if (![b isKindOfClass:[UIButton class]] || b.hidden || b.alpha < 0.05 || !b.userInteractionEnabled || !b.window) return nil;
        CGRect r = CGRectInset([b convertRect:b.bounds toView:cell], -22, -22);
        if (CGRectContainsPoint(r, p)) return b;
    } @catch (NSException *e) {}
    return nil;
}
%group ActionButton2x
%hook YTBaseVideoCell
- (UIView *)hitTest:(CGPoint)p withEvent:(UIEvent *)ev { if (TRIs2xApp()) { UIView *b = TRActionButtonHit((UIView *)self, p, ev); if (b) return b; } return %orig; }
%end
%hook YTBaseCompactVideoCell
- (UIView *)hitTest:(CGPoint)p withEvent:(UIEvent *)ev { if (TRIs2xApp()) { UIView *b = TRActionButtonHit((UIView *)self, p, ev); if (b) return b; } return %orig; }
%end
%hook YTBaseVideoCollectionViewCell
- (UIView *)hitTest:(CGPoint)p withEvent:(UIEvent *)ev { if (TRIs2xApp()) { UIView *b = TRActionButtonHit((UIView *)self, p, ev); if (b) return b; } return %orig; }
%end
%end
%ctor {
    %init; // the file's ungrouped hooks
    if (TRIs2xApp() && NSClassFromString(@"YTBaseVideoCell") && NSClassFromString(@"YTBaseCompactVideoCell") && NSClassFromString(@"YTBaseVideoCollectionViewCell")) { %init(ActionButton2x); }
}

#pragma mark - Channel Parsing

%hook YTChannelParser

-(id)parseElement:(id)body error:(NSError*)error {
    if ([body isKindOfClass:[NSDictionary class]]) {
        TRChannelTranslator *translator = [[[TRChannelTranslator alloc] init] autorelease];
        NSError *translatorError = nil;
        id channel = [translator translateJSON:body error:&translatorError];
        
        if (translatorError) {
            NSLog(@"TRChannelTranslator error: %@", translatorError);
            error = translatorError;
        }
        
        return channel;
    } else {
        NSLog(@"YTChannelParser: input is not NSDictionary");
        return nil;
    }
}

%end

%hook YTEventsFeedController 

// optimization: instead of doing the channel request 20 thousand times, we sneak the channel's icon inside the request and use that instead.
-(void)loadAvatarForEvent:(YTEvent*)entry {
    if ([entry action] != 9) {
        NSURL *profilePicture = nil;
        if ([[[entry video] uploaderChannelID] isEqualToString:[entry authorUserID]]) {
            profilePicture = objc_getAssociatedObject([entry video], "uploaderChannelProfilePicture");
        }

        if (profilePicture) {
            YTImageService *imageService = [(YTServices*)[self valueForKey:l(@"services")] imageService];
            [imageService makeImageRequestWithURL:profilePicture responseBlock:^(id image, BOOL unk2) {
                [self setAvatar:image forEntry:entry];
                [self updateCellForEntry:entry animated:YES];
            } errorBlock:^(NSError *error){
                
            }];
        } else {
            return %orig;
        }
    }
}

-(void)loadChannelThumbnailForEvent:(YTEvent*)entry {
    if (![entry isYouTubeAuthored]) {
        NSURL *profilePicture = nil;
        if ([[[entry video] uploaderChannelID] isEqualToString:[entry authorUserID]]) {
            profilePicture = objc_getAssociatedObject([entry video], "uploaderChannelProfilePicture");
        }

        if (profilePicture) {
            YTImageService *imageService = [self valueForKey:l(@"imageService")];
            [imageService makeImageRequestWithURL:profilePicture responseBlock:^(id image, BOOL unk2) {
                [self setChannelThumbnail:image forEntry:entry];
                [self updateCellForEntry:entry animated:YES];
            } errorBlock:^(NSError *error){
                
            }];
        } else {
            return %orig;
        }
    }
}

-(void)loadUploaderThumbnailWithID:(NSString*)channelId forEntry:(YTEvent*)entry {
    // NSLog(@"entry class type -> %@", NSStringFromClass([entry class]));
    NSURL *profilePicture = nil;
    if ([[[entry video] uploaderChannelID] isEqualToString:[entry authorUserID]]) {
        profilePicture = objc_getAssociatedObject([entry video], "uploaderChannelProfilePicture");
    }

    BOOL hasSel = NO;
    if ([version() isEqualToString:@"1.2.1"]) {
        hasSel = [(id<YTFeedViewProtocol>)[self valueForKey:l(@"feedView")] cellsRespondToSelector:@selector(setUploaderThumbnail:animated:)];
    } else {
        hasSel = [(id<YTFeedViewProtocol>)[self valueForKey:l(@"feedView")] cellsRespondToSelector:@selector(setUploaderThumbnail:animated:) forEntry:entry];
    }

    if (profilePicture) {
        if (channelId != nil
            && hasSel != NO) {

                YTImageService *imageService = [self valueForKey:l(@"imageService")];
                [imageService makeImageRequestWithURL:profilePicture responseBlock:^(id image, BOOL unk2) {
                    [self setUploaderThumbnail:image forEntry:entry];
                    [self updateCellForEntry:entry animated:YES];
                } errorBlock:^(NSError *error){
                    
                }];
        }
        
    } else {
        return %orig;
    }
}

// 2.0.0
-(void)loadChannelThumbnailForEvent:(YTEvent*)entry inCell:(YTEventCell_iPhone*)inCell { // YTEventCell_iPhone *should be* compatible with the ipad version
    if ([entry isYouTubeAuthored]) {
        [inCell setChannelThumbnail:[self valueForKey:l(@"YouTubeSystemChannelImage")] animated:0];
    } else {
        NSURL *profilePicture = nil;
        if ([[[entry video] uploaderChannelID] isEqualToString:[entry authorUserID]]) {
            profilePicture = objc_getAssociatedObject([entry video], "uploaderChannelProfilePicture");
        }

        if (profilePicture) {
            YTImageService *imageService = [self valueForKey:l(@"imageService")];
            [imageService makeImageRequestWithURL:profilePicture responseBlock:^(id image, BOOL unk2) {
                [inCell setChannelThumbnail:image animated:0];
            } errorBlock:^(NSError *error){
                
            }];
        } else {
            return %orig;
        }
    }
}



%end

%hook YTVideosFeedController
    
-(void)loadChannelThumbnailWithVideo:(YTVideo*)entry {
    NSURL *profilePicture = objc_getAssociatedObject(entry, "uploaderChannelProfilePicture");
    
    BOOL hasSel = NO;
    if ([version() isEqualToString:@"1.2.1"]) {
        hasSel = [(id<YTFeedViewProtocol>)[self valueForKey:l(@"feedView")] cellsRespondToSelector:@selector(setUploaderThumbnail:animated:)];
    } else {
        hasSel = [(id<YTFeedViewProtocol>)[self valueForKey:l(@"feedView")] cellsRespondToSelector:@selector(setUploaderThumbnail:animated:) forEntry:entry];
    }

    if (profilePicture && hasSel) {
        YTImageService *imageService = [self valueForKey:l(@"imageService")];
        [imageService makeImageRequestWithURL:profilePicture responseBlock:^(id image, BOOL unk2) {
            [self setUploaderThumbnail:image forEntry:entry];
            [self updateCellForEntry:entry animated:YES];
        } errorBlock:^(NSError *error){
            
        }];
    } else {
        NSLog(@"sad");
        return %orig;
    }
}

-(void)loadChannelThumbnailForVideo:(YTVideo*)entry inCell:(YTEventCell_iPhone*)inCell { // YTEventCell_iPhone *should be* compatible with the ipad version
    NSURL *profilePicture = objc_getAssociatedObject(entry, "uploaderChannelProfilePicture");

    if (profilePicture && [inCell respondsToSelector:@selector(setChannelThumbnail:animated:)]) {
        YTImageService *imageService = [self valueForKey:l(@"imageService")];
        [imageService makeImageRequestWithURL:profilePicture responseBlock:^(id image, BOOL unk2) {
            [inCell setChannelThumbnail:image animated:0];
        } errorBlock:^(NSError *error){
            
        }];
    } else {
        return %orig;
    }
}

%end

#pragma mark - "Add channels" (the 1.x channel store): recommended channels

// The guide's "Add channels" entry asks the long-gone GData users/default/suggestion?type=channel feed. Answer it with the
// channels behind the videos YouTube recommends now (the home feed, signed in when possible; trending tops it up), as the
// app's own YTChannel entries.
extern void TRPostInnerTubeShared(NSString *endpoint, NSDictionary *body, void (^cb)(NSDictionary *json, NSInteger code, NSError *err));

static NSString *TRCSText(id t) {
    if ([t isKindOfClass:[NSString class]]) return t;
    if (![t isKindOfClass:[NSDictionary class]]) return nil;
    if ([t[@"simpleText"] isKindOfClass:[NSString class]]) return t[@"simpleText"];
    if ([t[@"content"] isKindOfClass:[NSString class]]) return t[@"content"];
    if ([t[@"runs"] isKindOfClass:[NSArray class]] && [t[@"runs"] count] && [t[@"runs"][0] isKindOfClass:[NSDictionary class]]) return t[@"runs"][0][@"text"];
    return nil;
}
static NSString *TRCSBrowseId(id e) {
    if (![e isKindOfClass:[NSDictionary class]]) return nil;
    if ([e[@"innertubeCommand"] isKindOfClass:[NSDictionary class]]) e = e[@"innertubeCommand"];
    id b = [e[@"browseEndpoint"] isKindOfClass:[NSDictionary class]] ? e[@"browseEndpoint"][@"browseId"] : nil;
    return [b isKindOfClass:[NSString class]] && [b hasPrefix:@"UC"] ? b : nil;
}
static NSString *TRCSThumb(id node, int depth) {
    if (depth < 0) return nil;
    if ([node isKindOfClass:[NSArray class]]) { for (id v in node) { NSString *s = TRCSThumb(v, depth - 1); if (s) return s; } return nil; }
    if (![node isKindOfClass:[NSDictionary class]]) return nil;
    for (NSString *k in @[@"thumbnails", @"sources"]) {
        NSArray *a = node[k];
        if ([a isKindOfClass:[NSArray class]] && [a count] && [[a lastObject] isKindOfClass:[NSDictionary class]]) {
            NSString *u = [a lastObject][@"url"];
            if ([u isKindOfClass:[NSString class]] && [u length]) return [u hasPrefix:@"//"] ? [@"https:" stringByAppendingString:u] : u;
        }
    }
    for (id v in [node allValues]) { NSString *s = TRCSThumb(v, depth - 1); if (s) return s; }
    return nil;
}
// one entry per video: its channel (id from the owner link, name from the byline, picture from the channel avatar)
static void TRCSCollect(id node, NSMutableArray *out, NSMutableSet *seen) {
    if ([node isKindOfClass:[NSArray class]]) { for (id v in node) TRCSCollect(v, out, seen); return; }
    if (![node isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *d = node;
    if ([d[@"channelRenderer"] isKindOfClass:[NSDictionary class]]) {
        NSDictionary *c = d[@"channelRenderer"];
        NSString *cid = [c[@"channelId"] isKindOfClass:[NSString class]] ? c[@"channelId"] : nil;
        NSString *name = TRCSText(c[@"title"]);
        if ([cid length] && [name length] && ![seen containsObject:cid]) {
            [seen addObject:cid];
            [out addObject:@{ @"id": cid, @"name": name, @"thumb": TRCSThumb(c[@"thumbnail"], 3) ?: @"" }];
        }
        return;
    }
    NSDictionary *v = nil;
    for (NSString *k in @[@"videoRenderer", @"compactVideoRenderer", @"gridVideoRenderer", @"videoWithContextRenderer"]) if ([d[k] isKindOfClass:[NSDictionary class]]) { v = d[k]; break; }
    if (v) {
        NSString *cid = nil, *name = nil;
        for (NSString *k in @[@"ownerText", @"longBylineText", @"shortBylineText"]) {
            NSArray *runs = [v[k] isKindOfClass:[NSDictionary class]] ? v[k][@"runs"] : nil;
            for (NSDictionary *r in ([runs isKindOfClass:[NSArray class]] ? runs : @[])) {
                if (![r isKindOfClass:[NSDictionary class]]) continue;
                NSString *b = TRCSBrowseId(r[@"navigationEndpoint"]);
                if (b) { cid = b; name = r[@"text"]; break; }
            }
            if (cid) break;
        }
        if (!cid) cid = TRCSBrowseId([v[@"channelThumbnail"] isKindOfClass:[NSDictionary class]] ? v[@"channelThumbnail"][@"channelThumbnailWithLinkRenderer"][@"navigationEndpoint"] : nil);
        if (!name) name = TRCSText(v[@"shortBylineText"]) ?: TRCSText(v[@"longBylineText"]);
        if ([cid length] && [name length] && ![seen containsObject:cid]) {
            [seen addObject:cid];
            NSString *thumb = TRCSThumb(v[@"channelThumbnailSupportedRenderers"] ?: v[@"channelThumbnail"], 6);
            [out addObject:@{ @"id": cid, @"name": name, @"thumb": thumb ?: @"" }];
        }
        return;
    }
    if ([d[@"lockupViewModel"] isKindOfClass:[NSDictionary class]]) {
        // the newer lockups: the avatar's tap goes to the channel, the first metadata row names it
        NSDictionary *lv = d[@"lockupViewModel"];
        NSString *cid = nil, *name = nil, *thumb = nil;
        NSMutableArray *st = [NSMutableArray arrayWithObject:lv];
        while ([st count] && !(cid && name)) {
            id n = [st lastObject]; [st removeLastObject];
            if ([n isKindOfClass:[NSArray class]]) { [st addObjectsFromArray:n]; continue; }
            if (![n isKindOfClass:[NSDictionary class]]) continue;
            if (!cid && [n[@"avatarViewModel"] isKindOfClass:[NSDictionary class]]) thumb = TRCSThumb(n[@"avatarViewModel"], 4);
            if (!cid) { NSString *b = TRCSBrowseId(n[@"onTap"]) ?: TRCSBrowseId(n[@"rendererContext"] ? n[@"rendererContext"][@"commandContext"][@"onTap"] : nil); if (b) cid = b; }
            if (!name && [n[@"metadataRows"] isKindOfClass:[NSArray class]] && [n[@"metadataRows"] count]) {
                NSArray *parts = [n[@"metadataRows"][0] isKindOfClass:[NSDictionary class]] ? n[@"metadataRows"][0][@"metadataParts"] : nil;
                if ([parts isKindOfClass:[NSArray class]] && [parts count]) name = TRCSText([parts[0] isKindOfClass:[NSDictionary class]] ? parts[0][@"text"] : nil);
            }
            [st addObjectsFromArray:[n allValues]];
        }
        if ([cid length] && [name length] && ![seen containsObject:cid]) {
            [seen addObject:cid];
            [out addObject:@{ @"id": cid, @"name": name, @"thumb": thumb ?: @"" }];
        }
        return;
    }
    for (id x in [d allValues]) TRCSCollect(x, out, seen);
}

// "1.2M subscribers" / "1,234 videos" / "12K" -> a number
static unsigned long long TRCSNumber(NSString *t) {
    if (![t isKindOfClass:[NSString class]] || ![t length]) return 0;
    NSString *c = [[t lowercaseString] stringByReplacingOccurrencesOfString:@"," withString:@""];
    NSScanner *sc = [NSScanner scannerWithString:c];
    [sc setCharactersToBeSkipped:[[NSCharacterSet characterSetWithCharactersInString:@"0123456789."] invertedSet]];
    double v = 0;
    if (![sc scanDouble:&v]) return 0;
    NSString *rest = [[c substringFromIndex:[sc scanLocation]] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if ([rest hasPrefix:@"k"]) v *= 1e3; else if ([rest hasPrefix:@"m"]) v *= 1e6; else if ([rest hasPrefix:@"b"]) v *= 1e9;
    return (unsigned long long)v;
}
// the channel page header's "@handle • 1.2M subscribers • 345 videos" row (and the older c4 header's own fields)
static void TRCSCountsFromChannelPage(NSDictionary *j, unsigned long long *subs, unsigned long long *videos) {
    NSMutableArray *parts = [NSMutableArray array];
    NSMutableArray *st = [NSMutableArray arrayWithObject:j[@"header"] ?: @{}];
    while ([st count]) {
        id n = [st lastObject]; [st removeLastObject];
        if ([n isKindOfClass:[NSArray class]]) { [st addObjectsFromArray:n]; continue; }
        if (![n isKindOfClass:[NSDictionary class]]) continue;
        if ([n[@"metadataParts"] isKindOfClass:[NSArray class]])
            for (id mp in n[@"metadataParts"]) { NSString *t = TRCSText([mp isKindOfClass:[NSDictionary class]] ? mp[@"text"] : nil); if ([t length]) [parts addObject:t]; }
        for (NSString *k in @[@"subscriberCountText", @"videosCountText"]) { NSString *t = TRCSText(n[k]); if ([t length]) [parts addObject:t]; }
        [st addObjectsFromArray:[n allValues]];
    }
    NSMutableArray *numeric = [NSMutableArray array];
    for (NSString *t in parts) {
        NSString *l = [t lowercaseString];
        if ([l hasPrefix:@"@"]) continue;
        if (!*subs && [l rangeOfString:@"subscriber"].location != NSNotFound) { *subs = TRCSNumber(t); continue; }
        if (!*videos && [l rangeOfString:@"video"].location != NSNotFound) { *videos = TRCSNumber(t); continue; }
        if ([t rangeOfCharacterFromSet:[NSCharacterSet decimalDigitCharacterSet]].location != NSNotFound) [numeric addObject:t];
    }
    // another language: the row lists subscribers, then videos
    if (!*subs && [numeric count] > 0) *subs = TRCSNumber(numeric[0]);
    if (!*videos && [numeric count] > 1) *videos = TRCSNumber(numeric[1]);
}

static id TRCSMakeChannel(NSDictionary *c) {
    Class cls = NSClassFromString(@"YTChannel");
    id ch = [cls alloc];
    NSURL *th = [c[@"thumb"] length] ? [NSURL URLWithString:c[@"thumb"]] : nil;
    unsigned long long vc = [c[@"videos"] unsignedLongLongValue], sc = [c[@"subs"] unsignedLongLongValue];
    SEL s4 = @selector(initWithDisplayName:channelID:title:summary:updated:videoCount:thumbnailURL:subscribersCount:paidContent:parentChannelURLs:);
    SEL s3 = @selector(initWithDisplayName:channelID:summary:updated:videoCount:thumbnailURL:subscribersCount:paidContent:parentChannelURLs:);
    SEL s2 = @selector(initWithDisplayName:channelID:summary:updated:videoCount:thumbnailURL:subscribersCount:paidContent:);
    SEL s1 = @selector(initWithDisplayName:channelID:summary:updated:videoCount:thumbnailURL:subscribersCount:);
    if ([cls instancesRespondToSelector:s4])
        return [((id (*)(id, SEL, id, id, id, id, id, unsigned long long, id, unsigned long long, BOOL, id))objc_msgSend)(ch, s4, c[@"name"], c[@"id"], c[@"name"], @"", [NSDate date], vc, th, sc, NO, nil) autorelease];
    if ([cls instancesRespondToSelector:s3])
        return [((id (*)(id, SEL, id, id, id, id, unsigned long long, id, unsigned long long, BOOL, id))objc_msgSend)(ch, s3, c[@"name"], c[@"id"], @"", [NSDate date], vc, th, sc, NO, nil) autorelease];
    if ([cls instancesRespondToSelector:s2])
        return [((id (*)(id, SEL, id, id, id, id, unsigned long long, id, unsigned long long, BOOL))objc_msgSend)(ch, s2, c[@"name"], c[@"id"], @"", [NSDate date], vc, th, sc, NO) autorelease];
    if ([cls instancesRespondToSelector:s1])
        return [((id (*)(id, SEL, id, id, id, id, unsigned long long, id, unsigned long long))objc_msgSend)(ch, s1, c[@"name"], c[@"id"], @"", [NSDate date], vc, th, sc) autorelease];
    [ch release];
    return nil;
}

// every listed channel's page, at most 6 at a time and 8 s in all: its subscriber and video counts
static void TRCSFillCounts(NSMutableArray *found, void (^done)(void)) {
    NSUInteger n = MIN([found count], (NSUInteger)40);
    if (!n) { done(); return; }
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        dispatch_group_t g = dispatch_group_create();
        dispatch_semaphore_t slots = dispatch_semaphore_create(6);
        NSLock *lock = [[NSLock alloc] init];
        __block NSUInteger filled = 0;
        NSDate *until = [NSDate dateWithTimeIntervalSinceNow:8];
        for (NSUInteger i = 0; i < n; i++) {
            if ([until timeIntervalSinceNow] <= 0) break;
            if (dispatch_semaphore_wait(slots, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX([until timeIntervalSinceNow], 0) * NSEC_PER_SEC)))) break;
            NSDictionary *c = found[i];
            dispatch_group_enter(g);
            TRPostInnerTubeShared(@"browse", @{ @"browseId": c[@"id"] }, ^(NSDictionary *j, NSInteger code, NSError *err) {
                unsigned long long subs = 0, videos = 0;
                if ([j isKindOfClass:[NSDictionary class]]) TRCSCountsFromChannelPage(j, &subs, &videos);
                if (subs || videos) {
                    NSMutableDictionary *m = [[c mutableCopy] autorelease];
                    m[@"subs"] = @(subs); m[@"videos"] = @(videos);
                    [lock lock]; found[i] = m; filled++; [lock unlock];
                }
                dispatch_semaphore_signal(slots);
                dispatch_group_leave(g);
            });
        }
        dispatch_group_wait(g, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX([until timeIntervalSinceNow], 0.5) * NSEC_PER_SEC)));
        [lock lock];
        NSLog(@"[TubeReplacer] channel store: counts for %lu of %lu channel(s)", (unsigned long)filled, (unsigned long)n);
        [lock unlock];
        done();
    });
}

%hook YTGDataService

- (void)makeMyChannelRecommendationsRequest:(id)request responseBlock:(id)responseBlock errorBlock:(id)errorBlock {
    id rb = [responseBlock copy], eb = [errorBlock copy], me = [self retain];
    NSMutableArray *found = [[NSMutableArray alloc] init];
    NSMutableSet *seen = [[NSMutableSet alloc] init];
    void (^build)(void) = [^{
        NSMutableArray *entries = [NSMutableArray array];
        for (NSDictionary *c in found) { id ch = TRCSMakeChannel(c); if (ch) [entries addObject:ch]; if ([entries count] >= 40) break; }
        NSLog(@"[TubeReplacer] channel store: %lu recommended channel(s)", (unsigned long)[entries count]);
        id page = nil;
        Class pageCls = NSClassFromString(@"YTPage");
        SEL pageSel = @selector(initWithEntries:totalResults:entriesPerPage:startIndex:nextURL:previousURL:);
        SEL pageTokSel = @selector(initWithEntries:totalResults:entriesPerPage:nextToken:previousToken:);
        if ([pageCls instancesRespondToSelector:pageSel])
            page = [((id (*)(id, SEL, id, unsigned, unsigned, unsigned, id, id))objc_msgSend)([pageCls alloc], pageSel, entries, (unsigned)[entries count], (unsigned)MAX([entries count], 1u), 1u, nil, nil) autorelease];
        else if ([pageCls instancesRespondToSelector:pageTokSel])
            page = [((id (*)(id, SEL, id, unsigned, unsigned, id, id))objc_msgSend)([pageCls alloc], pageTokSel, entries, (unsigned)[entries count], (unsigned)MAX([entries count], 1u), nil, nil) autorelease];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (page) ((void (*)(id, SEL, id, id))objc_msgSend)(me, @selector(performResponseBlock:response:), rb, page);
            else ((void (*)(id, SEL, id, id))objc_msgSend)(me, NSSelectorFromString(@"performErrorBlock:error:"), eb, [NSError errorWithDomain:@"TubeReplacer" code:1 userInfo:@{ NSLocalizedDescriptionKey: @"No channels." }]);
            [rb release]; [eb release]; [me release]; [found release]; [seen release];
        });
    } copy];
    // the store shows each channel's subscriber and video counts: the pages hold them, the feeds don't
    void (^finish)(void) = [^{ TRCSFillCounts(found, ^{ build(); [build release]; }); } copy];
    TRPostInnerTubeShared(@"browse", @{ @"browseId": @"FEwhat_to_watch" }, ^(NSDictionary *home, NSInteger code, NSError *err) {
        TRCSCollect(home[@"contents"], found, seen);
        NSLog(@"[TubeReplacer] channel store: home http=%ld -> %lu channel(s)", (long)code, (unsigned long)[found count]);
        if ([found count] >= 20) { finish(); [finish release]; return; }
        // signed out (or an empty home): popular channels per topic from channel search, the way the store grouped them
        __block void (^next)(NSUInteger) = nil;
        NSArray *topics = @[@"music", @"gaming", @"comedy", @"news", @"sports", @"science", @"animation", @"cooking"];
        next = [^(NSUInteger i) {
            if (i >= [topics count] || [found count] >= 40) { finish(); [finish release]; [next release]; return; }
            TRPostInnerTubeShared(@"search", @{ @"query": topics[i], @"params": @"EgIQAg==" }, ^(NSDictionary *sj, NSInteger code2, NSError *err2) {
                NSUInteger before = [found count];
                TRCSCollect(sj[@"contents"], found, seen);
                NSLog(@"[TubeReplacer] channel store: + \"%@\" channels http=%ld -> %lu", topics[i], (long)code2, (unsigned long)([found count] - before));
                next(i + 1);
            });
        } copy];
        next(0);
    });
}

%end
