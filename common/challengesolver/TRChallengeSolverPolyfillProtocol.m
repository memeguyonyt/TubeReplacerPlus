#import <UIKit/UIKit.h>
#include "TRChallengeSolverPolyfillProtocol.h"

@implementation TRChallengeSolverPolyfillProtocol

+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    NSString *path = request.URL.path;

    if ([path isEqualToString:@"/ytscframe"]) {
        return YES;
    }
    // accounts sign-in's botguard frame (upstream 6b3b27d): the same polyfilled page
    // Only for the old WebKit it was written for (iOS 4 - 6): on iOS 7+ the page's own frame works, and the polyfilled copy left
    // the sign-in page (e.g. YouTube Music 1.10 on iOS 9) loading forever.
    if ([path isEqualToString:@"/_/bscframe"]) {
        static int oldWebKit = -1;
        if (oldWebKit < 0) oldWebKit = [[[UIDevice currentDevice] systemVersion] floatValue] < 7.0 ? 1 : 0;
        if (oldWebKit) NSLog(@"[TubeReplacer] sign-in: serving the polyfilled botguard frame for %@", request.URL.host);
        return oldWebKit == 1;
    }

    return NO;
}

+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request {
    return request;
}

- (void)startLoading {
    NSString *path = @"/Library/Application Support/TubeReplacer/ytscframe.html";

    NSError *error = nil;
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&error];

    if (!data || error) {
        NSLog(@"[TRURLProtocol] Failed to load file: %@", error);
        [self.client URLProtocol:self didFailWithError:error];
        return;
    }

    NSURLResponse *response =
        [[NSURLResponse alloc] initWithURL:self.request.URL
                                   MIMEType:@"text/html"
                      expectedContentLength:data.length
                           textEncodingName:@"utf-8"];

    [self.client URLProtocol:self didReceiveResponse:response
          cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    [response release];

    [self.client URLProtocol:self didLoadData:data];
    [self.client URLProtocolDidFinishLoading:self];
}

- (void)stopLoading {}

@end