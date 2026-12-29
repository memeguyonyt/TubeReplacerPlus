// trc.h - TubeReplacerClients: shared declarations
// Emulates the dead YouTube backends (GData v2 feeds, get_video_info, the old watch page, the v3 JSON-RPC
// endpoints and a few app specific servers) for third party YouTube clients, from InnerTube.
#import <Foundation/Foundation.h>

void TRCLogf(NSString *format, ...) NS_FORMAT_FUNCTION(1,2);
#define TRCLog(fmt, ...) TRCLogf(@"[TubeReplacerClients] " fmt, ##__VA_ARGS__)

@class YoutubeClientType;

// ---- trc_it.m: InnerTube access and extraction ----
// Video model keys: id title author authorId views(NSNumber) duration(NSNumber, seconds) published(NSDate) desc keywords category position
// Playlist model:   id title count author authorId thumb desc   Channel model: id title thumb subs desc
NSDictionary *TRCPost(NSString *endpoint, NSData *body, YoutubeClientType *client);
NSArray *TRCListItems(NSString *key, NSString *kind, NSInteger start, NSInteger max, BOOL *hasMore,
                      NSString *endpoint, NSData *(^firstBody)(void), YoutubeClientType *client);
NSDictionary *TRCVideoDetails(NSString *vid);            // model for one video (player videoDetails + microformat)
void TRCForgetPlayer(NSString *vid);
NSDictionary *TRCFindPlayer(NSString *vid);               // a playable answer with adaptive streams, kept for the local streams
NSDictionary *TRCStreamFor(NSString *vid);               // @{ url, ua, length, title, author, seconds } for an mp4 stream, or nil (@{ error } when none)
NSString *TRCResolveChannelId(NSString *name);          // user name / handle / "UC..." -> channel id
NSArray *TRCRelated(NSString *vid, NSInteger start, NSInteger max, BOOL *hasMore);
NSArray *TRCComments(NSString *vid, NSInteger start, NSInteger max, BOOL *hasMore);
NSArray *TRCSearch(NSString *q, NSString *kind, int sortBy, NSInteger start, NSInteger max, BOOL *hasMore);
NSArray *TRCPlaylistVideos(NSString *pid, NSInteger start, NSInteger max, BOOL *hasMore);
NSArray *TRCChannelUploads(NSString *cid, NSInteger start, NSInteger max, BOOL *hasMore);
NSArray *TRCChannelPlaylists(NSString *cid, NSInteger start, NSInteger max, BOOL *hasMore);
NSDictionary *TRCChannelInfo(NSString *cid);
NSArray *TRCTrending(NSInteger start, NSInteger max, BOOL *hasMore);
NSArray *TRCCaptionTracks(NSString *vid);                // @[ @{ lang, name, url } ]

// ---- trc_util.m ----
NSString *TRCXMLEscape(NSString *s);
NSString *TRCURLEncode(NSString *s);
NSString *TRCISODate(NSDate *d);
NSString *TRCISODuration(NSInteger seconds);             // PT1H2M3S
NSDictionary *TRCQueryOf(NSURL *url, NSData *body);
NSString *TRCJSONString(id obj);
NSString *TRCDecodeURL(NSString *s);
NSString *TRCRouteURLFor(NSString *vid, int height, int itag); // the local stream of one quality (height 0 = default)
NSString *TRCRouteURL(NSString *vid);                    // local stream URL for a video id
NSString *TRCThumb(NSString *vid, NSString *name);

// ---- trc_gdata.m ----
// Returns @{ status, type, body } or nil when the URL is not a GData URL
NSDictionary *TRCHandleGData(NSURL *url, NSString *method, NSData *body);
// ---- trc_v3.m ----
NSDictionary *TRCHandleV3(NSURL *url, NSString *method, NSData *body);
// ---- trc_video.m ----
NSDictionary *TRCHandleVideoInfo(NSURL *url);
NSDictionary *TRCHandleWatchPage(NSURL *url);
NSDictionary *TRCHandleTimedText(NSURL *url);
NSDictionary *TRCHandleCustom(NSURL *url, NSString *method, NSData *body);   // app specific backends

// ---- trc_auth.m: Google sign-in emulation and account access ----
BOOL TRCAuthHasAccount(void);
NSDictionary *TRCAuthInfo(void);
BOOL TRCAuthActive(void);
void TRCAuthSetActive(BOOL on);
void TRCAuthApply(NSMutableURLRequest *r);
void TRCAuthPrepare(NSURLRequest *req);
BOOL TRCAuthOwns(NSURL *url);
NSDictionary *TRCHandleAuth(NSURL *url, NSString *method, NSData *body);   // may carry @"location" for a redirect
NSString *TRCAuthChannelId(void);
BOOL TRCAuthSubscribe(NSString *cid, BOOL on);
BOOL TRCAuthRate(NSString *vid, NSString *rating);   // like / dislike / none
BOOL TRCAuthPlaylistEdit(NSString *pid, NSString *vid, BOOL add);
NSString *TRCAuthPlaylistCreate(NSString *title, NSString *desc);
BOOL TRCAuthPlaylistDelete(NSString *pid);
NSArray *TRCAuthFeed(NSString *what, NSInteger start, NSInteger max, BOOL *more, NSString **kind);
void TRCAuthSignOut(void);
NSDictionary *TRCHandleGetVideo(NSURL *url);   // youtube.com/get_video?video_id=..&t=.. -> redirect to the stream
NSDictionary *TRCHandleIframeApi(NSURL *url);   // youtube.com/iframe_api: a YT.Player on top of <video>
