#import <Foundation/Foundation.h>

// Merges YouTube's fragmented video-only and audio-only MP4 streams into one progressive MP4 (no transcoding),
// served on 127.0.0.1. The old apps then see an ordinary muxed stream. Blocking: call off the main thread.
// video / audio are player-JSON format dictionaries (url, mimeType, initRange, indexRange, ...).
// Returns @{ @"url": local URL, @"length": total bytes, @"seconds": duration } or nil with *why set.
NSDictionary *TRMuxCreate(NSDictionary *video, NSDictionary *audio, NSString *ua, NSString **why);

// okIndexes: which of `videos` made it (v<n>.m3u8 is the n-th of those)
NSString *TRHLSRemuxCreate(NSArray *videos, NSDictionary *audio, NSString *ua, NSArray **okIndexes, NSString **why);

NSString *TRMuxLazyURL(NSDictionary *video, NSDictionary *audio, NSString *ua);

NSString *TRMuxStartLocalJob(NSString *label, NSDictionary *(^job)(NSString **why));

int TRMuxJobWait(NSString *url, double seconds);

NSString *TRServeText(NSString *ext, NSString *mime, NSString *text);

NSString *TRProxyStream(NSString *url, NSString *ua, long long length, NSString *label, NSString *(^refresh)(void));

// Stable local route per video id for third-party clients; the resolver (blocking) returns @{ @"url", @"ua", @"length" }.
void TRSetStreamResolver(NSDictionary *(^resolver)(NSString *vid));
NSString *TRStreamRouteURL(NSString *vid);

// Third-party clients using CFNetwork directly: requests are redirected to 127.0.0.1/x/... and answered by `h` (reply dictionary: status, type, body, location)
void TRSetProxyHandler(NSDictionary *(^h)(NSString *method, NSString *url, NSDictionary *headers, NSData *body));
NSString *TRProxyURLFor(NSURL *url);

// HD for the stable per-video routes (other YouTube apps): a quality other than 360 sends the player to a local HLS stream
void TRSetRouteQuality(int height);
NSString *TRVisionHLS(NSString *vid, int maxHeight, NSString **why);
