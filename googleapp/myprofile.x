// myprofile.x
// TubeReplacer
//
// User profile request and parsing hooks

#include <Foundation/Foundation.h>
extern void TRNoteProfile(NSString *name, NSString *handle, NSString *photo);
extern void TRPostInnerTubeShared(NSString *endpoint, NSDictionary *body, void (^cb)(NSDictionary *json, NSInteger code, NSError *err));

// every {accountItem: ...} in a reply (the account list / switcher nest them differently)
static void TRProfileCollectItems(id n, NSMutableArray *out, int depth) {
    if (depth > 24) return;
    if ([n isKindOfClass:[NSDictionary class]]) {
        if ([n[@"accountItem"] isKindOfClass:[NSDictionary class]]) { [out addObject:n]; return; }
        for (id k in n) TRProfileCollectItems(n[k], out, depth + 1);
    } else if ([n isKindOfClass:[NSArray class]]) { for (id e in n) TRProfileCollectItems(e, out, depth + 1); }
}
// the account's page id (brand accounts have one), wherever it sits among the supported tokens
static NSString *TRProfilePageId(NSDictionary *account) {
    id ai = account[@"accountItem"], se = [ai isKindOfClass:[NSDictionary class]] ? ai[@"serviceEndpoint"] : nil;
    id sa = [se isKindOfClass:[NSDictionary class]] ? se[@"selectActiveIdentityEndpoint"] : nil;
    id toks = [sa isKindOfClass:[NSDictionary class]] ? sa[@"supportedTokens"] : nil;
    for (id t in ([toks isKindOfClass:[NSArray class]] ? toks : @[])) {
        id pt = [t isKindOfClass:[NSDictionary class]] ? t[@"pageIdToken"] : nil;
        id pid = [pt isKindOfClass:[NSDictionary class]] ? pt[@"pageId"] : nil;
        if ([pid isKindOfClass:[NSString class]] && [pid length]) return pid;
    }
    return nil;
}
#import <CoreGraphics/CoreGraphics.h>
#include "appheaders.h"
#include "Translators/TRTranslators.h"
#include "general.h"

#pragma mark - Request Building

%hook YTGDataRequest

+(id)requestForMyUserProfileWithAuth:(id)authentication {
    // Uses a special endpoint that returns account switcher data
    return [self requestWithURLString:@"https://m.youtube.com/getAccountSwitcherEndpoint" 
                       authentication:authentication];
}

%end

%hook YTGDataRequestFactory

-(id)requestForMyUserProfileWithAuth:(id)authentication {
    // Uses a special endpoint that returns account switcher data
    return [self requestWithURLString:@"https://m.youtube.com/getAccountSwitcherEndpoint" 
                       authentication:authentication];
}

%end

#pragma mark - Request Dispatch

%hook YTGDataService 

-(void)makeMyUserProfileRequestWithAuth:(GTMOAuth2Authentication*)auth responseBlock:(id)responseBlock errorBlock:(id)errorBlock {
    NSLog(@"[TubeReplacer] user profile: requested");
    id request;
    if ([version() isEqualToString:@"1.0.0"] || [version() isEqualToString:@"1.0.1"])  {
        request = [%c(YTGDataRequest) requestForMyUserProfileWithAuth:auth];
    } else {
        request = [(YTGDataRequestFactory*)[self valueForKey:l(@"GDataRequestFactory")] requestForMyUserProfileWithAuth:auth];

    }

    void (^originalResponseBlock)(id) = [responseBlock copy];
    void (^newResponseBlock)(id) = ^(NSArray *accounts) {
        if (!originalResponseBlock) return;
        // kinda annoyed this has to exist, buh oh well.
        NSDictionary *accountInfo = nil;
        for (NSDictionary *account in accounts) {
            // i hope this'll work
            if (![account isKindOfClass:[NSDictionary class]]) continue;
            NSString *accountPageId = TRProfilePageId(account);
            if ([auth pageID] == nil && accountPageId == nil) {
                accountInfo = account[@"accountItem"];
                break;
            }
            if ([accountPageId isEqualToString:[auth pageID]]) {
                accountInfo = account[@"accountItem"];
                break;
            }
        }

        if (!accountInfo) {
            // no page id matched (v10 reports none, or a different one): take the selected account, else the first.
            // Without a profile the app thinks there is no channel and answers commenting with "update your YouTube channel".
            for (NSDictionary *account in ([accounts isKindOfClass:[NSArray class]] ? accounts : @[])) {
                NSDictionary *ai = [account isKindOfClass:[NSDictionary class]] ? account[@"accountItem"] : nil;
                if (![ai isKindOfClass:[NSDictionary class]]) continue;
                if ([ai[@"isSelected"] boolValue]) { accountInfo = ai; break; }
                if (!accountInfo) accountInfo = ai;
            }
            NSLog(@"[TubeReplacer] user profile: no page id match, fell back to %@", accountInfo ? @"the selected/first account" : @"nothing");
        }
        if (!accountInfo) {
            NSLog(@"YTUserProfileParser: Could not find account info");
            originalResponseBlock(nil);
            return;
        }
        
        NSString *displayName = [TRJSONUtils stringFromJSON:accountInfo keyPath:@"accountName.simpleText"];
        
        NSString *channelHandle = [TRJSONUtils stringFromJSON:accountInfo keyPath:@"channelHandle.simpleText"];
        if ([channelHandle hasPrefix:@"@"]) {
            channelHandle = [channelHandle substringFromIndex:1];
        }
        
        {   // remember the YouTube identity for the Account tab and own-channel detection
            NSString *pu = [TRJSONUtils stringFromJSON:accountInfo keyPath:@"accountPhoto.thumbnails[0].url"];
            TRNoteProfile(displayName, channelHandle, pu);
        }
        NSString *bylineText = [TRJSONUtils stringFromJSON:accountInfo keyPath:@"accountByline.simpleText"];
        int subscribersCount = (int)[TRJSONUtils numberFromText:bylineText];
        
        NSString *thumbUrl = [TRJSONUtils stringFromJSON:accountInfo keyPath:@"accountPhoto.thumbnails[0].url"];
        NSURL *thumbnail = thumbUrl ? [NSURL URLWithString:thumbUrl] : nil;
        
        YTUserProfile *profile = nil;
        if ([version() isEqualToString:@"1.0.0"] || [version() isEqualToString:@"1.0.1"]) {
            profile = [[[%c(YTUserProfile) alloc] 
                initWithUsername:channelHandle
                displayName:displayName
                age:0
                thumbnailURL:thumbnail
                uploadsURL:[NSURL URLWithString:@"https://youtube.com"]
                playlistsURL:[NSURL URLWithString:@"https://youtube.com"]
                uploadedCount:0
                favoritesCount:0
                subscriptionsCount:0
                uploadViewsCount:0
                channelViewsCount:0
                subscribersCount:subscribersCount
            ] autorelease];
        } else if ([version() isEqualToString:@"1.1.0"])  {
            profile = [[[%c(YTUserProfile) alloc] 
                initWithDisplayName:displayName
                channelID:channelHandle
                age:0
                thumbnailURL:thumbnail
                uploadsURL:[NSURL URLWithString:@"https://youtube.com"]
                playlistsURL:[NSURL URLWithString:@"https://youtube.com"]
                uploadedCount:0
                favoritesCount:0
                subscriptionsCount:0
                uploadViewsCount:0
                channelViewsCount:0
                subscribersCount:subscribersCount
            ] autorelease];
        } else if ([version() isEqualToString:@"1.2.1"] || [version() isEqualToString:@"1.3.0"] || [version() isEqualToString:@"1.4.0"]) {
            profile = [[[%c(YTUserProfile) alloc] 
                initWithDisplayName:displayName
                hasChannel:true // i mean probably lmao
                channelID:channelHandle
                eligibleForChannel:true // i mean i guess??????
                googlePlusUserID:(channelHandle ?: @"1") // non-nil: a nil id marks the account as a lightweight one that must "update its YouTube channel" before commenting
                age:0
                thumbnailURL:thumbnail
                uploadsURL:[NSURL URLWithString:@"https://youtube.com"]
                playlistsURL:[NSURL URLWithString:@"https://youtube.com"]
                uploadedCount:0
                favoritesCount:0
                subscriptionsCount:0
                uploadViewsCount:0
                channelViewsCount:0
                subscribersCount:subscribersCount
            ] autorelease];
        } else if ([%c(YTUserProfile) instancesRespondToSelector:@selector(initWithDisplayName:userID:hasChannel:channelID:channelName:eligibleForChannel:googlePlusUserID:age:thumbnailURL:uploadsURL:playlistsURL:uploadedCount:favoritesCount:subscriptionsCount:uploadViewsCount:channelViewsCount:subscribersCount:)]) {
            // 2.3.1 and later add userID:
            profile = [[[%c(YTUserProfile) alloc]
                initWithDisplayName:displayName
                userID:channelHandle
                hasChannel:true
                channelID:channelHandle
                channelName:displayName
                eligibleForChannel:true
                googlePlusUserID:(channelHandle ?: @"1")
                age:0
                thumbnailURL:thumbnail
                uploadsURL:[NSURL URLWithString:@"https://youtube.com"]
                playlistsURL:[NSURL URLWithString:@"https://youtube.com"]
                uploadedCount:0
                favoritesCount:0
                subscriptionsCount:0
                uploadViewsCount:0
                channelViewsCount:0
                subscribersCount:subscribersCount
            ] autorelease];
        } else { // 2.0.0 - 2.2.0
            profile = [[[%c(YTUserProfile) alloc] 
                initWithDisplayName:displayName
                hasChannel:true // i mean probably lmao
                channelID:channelHandle
                channelName:displayName // I think channel name == display name?????
                eligibleForChannel:true // i mean i guess??????
                googlePlusUserID:(channelHandle ?: @"1") // non-nil: a nil id marks the account as a lightweight one that must "update its YouTube channel" before commenting
                age:0
                thumbnailURL:thumbnail
                uploadsURL:[NSURL URLWithString:@"https://youtube.com"]
                playlistsURL:[NSURL URLWithString:@"https://youtube.com"]
                uploadedCount:0
                favoritesCount:0
                subscriptionsCount:0
                uploadViewsCount:0
                channelViewsCount:0
                subscribersCount:subscribersCount
            ] autorelease];
        }
        NSLog(@"[TubeReplacer] user profile built: name=%@ channel=%@ (%@)", displayName, channelHandle, [profile class]);
        originalResponseBlock(profile);
    };

    // m.youtube.com/getAccountSwitcherEndpoint answers with an HTML page now, which the app's parser cannot read: the
    // profile request then fails, the account name/photo never show and (10.x) the comments panel crashes without a
    // profile. The signed-in InnerTube account list carries the same accountItem entries, so it goes first.
    id parser = [self valueForKey:l(@"userProfileParser")];
    void (^newBlock)(id) = [[newResponseBlock copy] autorelease];
    id errBlock = [[errorBlock copy] autorelease];
    [self retain];
    TRPostInnerTubeShared(@"account/accounts_list", @{}, ^(NSDictionary *json, NSInteger code, NSError *err) {
        NSMutableArray *items = [NSMutableArray array];
        @try { if (json && code < 400) TRProfileCollectItems(json, items, 0); } @catch (NSException *e) {}
        NSLog(@"[TubeReplacer] user profile: account list http=%ld, %lu account(s)%@", (long)code, (unsigned long)[items count], [items count] ? @"" : @", trying the switcher");
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([items count]) {
                @try { newBlock(items); }
                @catch (NSException *e) { NSLog(@"[TubeReplacer] user profile: building threw %@", e); }
            } else {
                [self makeGETRequest:request withParser:parser responseBlock:newBlock errorBlock:errBlock];
            }
            [self release];
        });
    });
}


-(void)makeMyManagedChannelsRequestWithAuth:(id)auth responseBlock:(id)responseBlock errorBlock:(id)errorBlock {
    // Initializers differ per version (10.11 dropped both legacy ones), so check at runtime.
    Class subCls = NSClassFromString(@"YTSubscription");
    Class pageCls = NSClassFromString(@"YTPage");
    SEL subSel = @selector(initWithDisplayName:channelID:type:publishedDate:updatedDate:countHint:unreadCount:editURL:thumbnailURL:);
    SEL pageSel = @selector(initWithEntries:totalResults:entriesPerPage:startIndex:nextURL:previousURL:);
    SEL pageTokSel = @selector(initWithEntries:totalResults:entriesPerPage:nextToken:previousToken:);
    NSMutableArray *entries = [NSMutableArray array];
    if (subCls && [subCls instancesRespondToSelector:subSel]) {
        id sub = [[[subCls alloc]
            initWithDisplayName:@"channel name" channelID:@"channel id" type:1
            publishedDate:[NSDate date] updatedDate:[NSDate date]
            countHint:0 unreadCount:0
            editURL:[NSURL URLWithString:@"https://youtube.com"]
            thumbnailURL:[NSURL URLWithString:@"https://youtube.com"]] autorelease];
        if (sub) [entries addObject:sub];
    }
    id page = nil;
    if (pageCls && [pageCls instancesRespondToSelector:pageSel]) {
        page = [[[pageCls alloc] initWithEntries:entries totalResults:entries.count entriesPerPage:1
            startIndex:1 nextURL:nil previousURL:nil] autorelease];
    } else if (pageCls && [pageCls instancesRespondToSelector:pageTokSel]) {
        page = [[[pageCls alloc] initWithEntries:entries totalResults:entries.count entriesPerPage:1
            nextToken:nil previousToken:nil] autorelease];
    }
    [self performResponseBlock:responseBlock response:page];
}


%end

#pragma mark - Profile Parsing

%hook YTUserProfileParser
    
-(id)parseElement:(id)body error:(NSError *)error {
    if (![body isKindOfClass:[NSDictionary class]]) {
        NSLog(@"YTUserProfileParser: input is not NSDictionary");
        return nil;
    }
    
    NSDictionary *data = body;
    NSArray *accounts = [TRJSONUtils arrayFromJSON:data 
        keyPath:@"data.actions[0].getMultiPageMenuAction.menu.multiPageMenuRenderer.sections[0].accountSectionListRenderer.contents[0].accountItemSectionRenderer.contents"];
    return accounts;
}

%end