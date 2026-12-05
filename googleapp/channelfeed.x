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
        void (^newResponseBlock)(id) = ^(id response) {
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
        };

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
