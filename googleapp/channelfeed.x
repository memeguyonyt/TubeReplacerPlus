// channelfeed.x
// TubeReplacer
//
// Channel uploaded videos hooks

#import <Foundation/Foundation.h>
#include "appheaders.h"
#include "Translators/TRTranslators.h"
#include "Translators/TRContinuation.h"
#include "general.h"

#import <objc/runtime.h>
static const char kTRChanKey;
static void TRTagChannel(id req, NSString *cid) {
    if (req && [cid isKindOfClass:[NSString class]])
        objc_setAssociatedObject(req, &kTRChanKey, cid, OBJC_ASSOCIATION_COPY_NONATOMIC);
}
// Channel id for an events request, always an NSString (or nil).
static NSString *TRChannelIdFor(id request) {
    NSString *t = objc_getAssociatedObject(request, &kTRChanKey);
    if ([t isKindOfClass:[NSString class]]) return t;
    id u = nil;
    @try { u = [request URL]; } @catch (NSException *e) {}
    if ([u isKindOfClass:[NSString class]]) return u;
    if ([u isKindOfClass:[NSURL class]]) {
        NSString *a = [(NSURL *)u absoluteString];
        NSRange tc = [a rangeOfString:@"trchannel="]; // 2.x: the channel rides in the URL (the request gets copied, losing the tag)
        if (tc.location != NSNotFound) {
            NSString *rest = [a substringFromIndex:NSMaxRange(tc)];
            NSRange amp = [rest rangeOfString:@"&"];
            return amp.location == NSNotFound ? rest : [rest substringToIndex:amp.location];
        }
        NSRange r = [a rangeOfString:@"UC" options:NSBackwardsSearch];
        if (r.location != NSNotFound && a.length >= r.location + 24) {
            NSString *c = [a substringWithRange:NSMakeRange(r.location, 24)];
            return c;
        }
        NSString *l = [(NSURL *)u lastPathComponent];
        if (l.length && ![l isEqualToString:@"browse"]) return l;
    }
    return nil;
}

#pragma mark - Request Building

%hook YTGDataRequest

+(id)requestForUploadedVideosWithChannelID:(NSString*)channelId {
    return [self requestWithURL:[NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/browse?prettyPrint=false"] 
                 authentication:nil 
                           body:[TRRequestBuilder browseBodyWithId:channelId 
                                                            params:@"EgZ2aWRlb3PyBgQKAjoA" 
                                                            client:[YoutubeClientType webMobileClient]]];
}

+(id)requestForEventsWithChannelID:(NSString*)channelId {
    // the dispatcher reads the channel id back from -URL, but newer apps run
    // the URL through GTMURLBuilder (raises on NSString). Build with a real URL
    // and swap the ivar afterwards.
    id req = [self requestWithURL:[NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/browse?prettyPrint=false"]
                 authentication:nil 
                           body:[TRRequestBuilder browseBodyWithId:channelId 
                                                            params:@"EgZ2aWRlb3PyBgQKAjoA" 
                                                            client:[YoutubeClientType webMobileClient]]];
    TRTagChannel(req, channelId);
    @try { [req setValue:channelId forKey:@"_URL"]; } @catch (NSException *e) {}
    return req;
}

%end

%hook YTGDataRequestFactory

-(id)requestForUploadedVideosWithChannelID:(NSString*)channelId {
    return [self requestWithURL:[NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/browse?prettyPrint=false"] 
                 authentication:nil 
                           body:[TRRequestBuilder browseBodyWithId:channelId 
                                                            params:@"EgZ2aWRlb3PyBgQKAjoA" 
                                                            client:[YoutubeClientType webMobileClient]]];
}

-(id)requestForEventsWithChannelID:(NSString*)channelId {
    NSString *v = version();
    if ([v hasPrefix:@"2.0."] || [v hasPrefix:@"2.1."] || [v hasPrefix:@"2.2."] || [v hasPrefix:@"2.3."]) {
        // 2.x: the activity tab's request goes through YTGDataFeedControllerDataSource, which copies and wraps it and throws on a
        // string URL: keep a real URL and carry the channel in it (TRChannelIdFor reads trchannel=)
        NSString *u = [NSString stringWithFormat:@"https://www.youtube.com/youtubei/v1/browse?prettyPrint=false&trchannel=%@", channelId ?: @""];
        id req = [self requestWithURL:[NSURL URLWithString:u] authentication:nil
                                 body:[TRRequestBuilder browseBodyWithId:channelId params:@"EgZ2aWRlb3PyBgQKAjoA" client:[YoutubeClientType webMobileClient]]];
        TRTagChannel(req, channelId);
        NSLog(@"[TubeReplacer] channel activity: request for %@", channelId);
        return req;
    }
    // the dispatcher reads the channel id back from -URL, but newer apps run
    // the URL through GTMURLBuilder (raises on NSString). Build with a real URL
    // and swap the ivar afterwards.
    id req = [self requestWithURL:[NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/browse?prettyPrint=false"]
                 authentication:nil 
                           body:[TRRequestBuilder browseBodyWithId:channelId 
                                                            params:@"EgZ2aWRlb3PyBgQKAjoA" 
                                                            client:[YoutubeClientType webMobileClient]]];
    TRTagChannel(req, channelId);
    @try { [req setValue:channelId forKey:@"_URL"]; } @catch (NSException *e) {}
    return req;
}

%end

#pragma mark - Request Dispatch

%hook YTGDataService

-(void)makeUploadedVideosRequest:(id)request responseBlock:(id)responseBlock errorBlock:(id)errorBlock {
    id actualRequest = request;
    if ([[request URL] isKindOfClass:[NSString class]]) {
        if ([version() isEqualToString:@"1.0.0"] || [version() isEqualToString:@"1.0.1"]) {
            actualRequest = [%c(YTGDataRequest) requestWithURL:[NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/browse?prettyPrint=false"] 
                    authentication:nil // i hope this wont cause issues... 
                            body:[TRRequestBuilder continueWithContext:[request URL] 
                                                                client:[YoutubeClientType webMobileClient]]];
        } else {
            actualRequest = [(YTGDataRequestFactory*)[self valueForKey:l(@"GDataRequestFactory")] requestWithURL:[NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/browse?prettyPrint=false"] 
                    authentication:nil // i hope this wont cause issues... 
                            body:[TRRequestBuilder continueWithContext:[request URL] 
                                                                client:[YoutubeClientType webMobileClient]]];
        }
    }

    [self makePOSTRequest:actualRequest 
               withParser:[self valueForKey:l(@"videoPageParser")] 
            responseBlock:responseBlock 
               errorBlock:errorBlock];
}

-(void)makeEventsRequest:(id)request responseBlock:(id)responseBlock errorBlock:(id)errorBlock
{
    id actualRequest = request;
    id newResponseBlock = responseBlock;
    id rawURL = nil;
    @try { rawURL = [request URL]; } @catch (NSException *e) {}
    NSString *chanId = TRChannelIdFor(request);
    if (![rawURL isKindOfClass:[TRContinuation class]] && !chanId) {
        // nothing usable to build a browse body from; let the app's own request fail normally
        if (errorBlock) { ((void (^)(id))errorBlock)([NSError errorWithDomain:@"TubeReplacer" code:-1 userInfo:nil]); }
        return;
    }

    if ([rawURL isKindOfClass:[TRContinuation class]]) {
        if ([version() isEqualToString:@"1.0.0"] || [version() isEqualToString:@"1.0.1"]) {
            actualRequest = [%c(YTGDataRequest) requestWithURL:[NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/browse?prettyPrint=false"] 
                    authentication:nil // i hope this wont cause issues... 
                            body:[TRRequestBuilder continueWithContext:[rawURL token]
                                                            client:[YoutubeClientType webMobileClient]]];
        } else {
            actualRequest = [(YTGDataRequestFactory*)[self valueForKey:l(@"GDataRequestFactory")] requestWithURL:[NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/browse?prettyPrint=false"] 
                    authentication:nil // i hope this wont cause issues... 
                            body:[TRRequestBuilder continueWithContext:[rawURL token]
                                                            client:[YoutubeClientType webMobileClient]]];
        }
    } else {
        if ([version() isEqualToString:@"1.0.0"] || [version() isEqualToString:@"1.0.1"]) {
            actualRequest = [%c(YTGDataRequest) requestWithURL:[NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/browse?prettyPrint=false"] 
                    authentication:nil 
                            body:[TRRequestBuilder getPopularVideosFromChannelId:chanId
                                                                client:[YoutubeClientType webMobileClient]]];
        } else {
            actualRequest = [(YTGDataRequestFactory*)[self valueForKey:l(@"GDataRequestFactory")] requestWithURL:[NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/browse?prettyPrint=false"] 
                    authentication:nil 
                            body:[TRRequestBuilder getPopularVideosFromChannelId:chanId
                                                                client:[YoutubeClientType webMobileClient]]];
        }
        void (^originalResponseBlock)(id) = [responseBlock copy];
        __block BOOL triedUploads = NO;
        __block void (^newResponseBlock)(id) = nil;
        id uploadsReq = [[(YTGDataRequestFactory*)[self valueForKey:l(@"GDataRequestFactory")] requestWithURL:[NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/browse?prettyPrint=false"]
                authentication:nil body:[TRRequestBuilder browseBodyWithId:chanId params:@"EgZ2aWRlb3PyBgQKAjoA" client:[YoutubeClientType webMobileClient]]] retain];
        newResponseBlock = [^(id response) {
            if (![[response entries] count] && !triedUploads && uploadsReq) {
                // the "popular" sort came back empty: the channel's latest uploads instead
                triedUploads = YES;
                NSLog(@"[TubeReplacer] channel activity %@: no popular videos, showing the uploads", chanId);
                [self makePOSTRequest:uploadsReq withParser:[self valueForKey:l(@"eventPageParser")] responseBlock:newResponseBlock errorBlock:errorBlock];
                return;
            }
            NSLog(@"[TubeReplacer] channel activity %@: %lu video(s)%@", chanId, (unsigned long)[[response entries] count], triedUploads ? @" (uploads)" : @" (popular)");
            [response setValue:nil forKey:l(@"nextURL")];
            for (YTEvent *event in [response entries]) {
                [event setValue:@5 forKey:l(@"action")];
                [event setValue:chanId forKey:l(@"authorUserID")];
                [event setValue:[[[self channelCache] objectForKey:chanId] displayName] forKey:l(@"authorDisplayName")];
                [[event video] setValue:chanId forKey:l(@"uploaderChannelID")];
                [[event video] setValue:[[[self channelCache] objectForKey:chanId] displayName] forKey:l(@"uploaderDisplayName")];
            }

            if (originalResponseBlock) {
                originalResponseBlock(response);
            }
        } copy];

        [self makePOSTRequest:actualRequest 
               withParser:[self valueForKey:l(@"eventPageParser")] 
            responseBlock:newResponseBlock 
               errorBlock:errorBlock];

               return;
        
    }

    [self makePOSTRequest:actualRequest 
               withParser:[self valueForKey:l(@"eventPageParser")] 
            responseBlock:newResponseBlock 
               errorBlock:errorBlock];
}

%end
