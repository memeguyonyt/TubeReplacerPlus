// this stuff has things for auth.
#import "challengesolver.h"
#import "challengesolver-webview.h"
#import "challengesolver-nsig.h"
#import "challengesolver-requests.h"
#import "challengesolver-potokens.h"

NSString *TRWebsafeFallbackToken = nil;

// botguard "identity" experiment: the challenge is fetched with this user agent and the webview is made to report the same one
NSString *TRBotguardUA = nil;
static int TRBVariant = 0;
static NSDate *TRLastStart = nil;
static NSString *const kTRBVariantUA[4] = {
    nil,
    @"Mozilla/5.0 (X11; Linux x86_64; rv:153.0) Gecko/20100101 Firefox/153.0",
    @"Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36",
    @"Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
};
static NSString *const kTRBVariantPlatform[4] = { nil, @"Linux x86_64", @"Win32", @"iPhone" };
static NSString *const kTRBVariantVendor[4] = { nil, @"", @"Google Inc.", @"Apple Computer, Inc." };

@implementation TRPOTokenSolver (Manager)

-(void)setupPOTokenGenerationWithAuth:(id)authentication {
    {
        @synchronized ([TRPOTokenSolver class]) {
            if (TRLastStart && [[NSDate date] timeIntervalSinceDate:TRLastStart] < 45) return; // one start at a time
            [TRLastStart release];
            TRLastStart = [[NSDate date] retain];
        }
    }
    self.isPOTokenEngineStarting = YES;
    NSDictionary *preferences = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/Preferences/dev.preloading.tubereplacer.preferences.plist"];
    if ([preferences[@"StreamType"] isEqualToString:@"web"] || [preferences[@"StreamType"] isEqualToString:@"mweb"] || preferences[@"StreamType"] == nil) {
        TRBotguardUA = kTRBVariantUA[TRBVariant];
        [self initWebViewWithCallback:^{
            if (TRBVariant > 0) {
                NSString *ua = kTRBVariantUA[TRBVariant];
                NSString *appv = [ua hasPrefix:@"Mozilla/"] ? [ua substringFromIndex:8] : ua;
                NSString *js = [NSString stringWithFormat:@"(function(){var o={userAgent:'%@',appVersion:'%@',platform:'%@',vendor:'%@'};for(var k in o){(function(k,v){try{Object.defineProperty(navigator,k,{get:function(){return v;},configurable:true});}catch(e){}try{Object.defineProperty(Object.getPrototypeOf(navigator),k,{get:function(){return v;},configurable:true});}catch(e){}})(k,o[k]);}})();", ua, appv, kTRBVariantPlatform[TRBVariant], kTRBVariantVendor[TRBVariant]];
                [self.webView stringByEvaluatingJavaScriptFromString:js];
            }
            if (!self.isNSigReady)
                [self setupNSig]; // this should be decently fast, and also threaded-ish that we shouldn't need to worry about how long this takes for the crucial webview to start
            [self fetchYTCfg:^(NSError *error) {
                if (error) {
                    NSLog(@"an error has occured fetching the botguard challenge! %@", error);
                    if (self.errorAlert) self.errorAlert([NSString stringWithFormat:@"botguard: fetching the challenge failed -> %@", error]);
                    // self.errorAlert(@"failed to fetch botguard challenge, videos might not play.");
                    self.isPOTokenEngineStarting = NO;
                    return;
                }

                [self startBotguardVM:^{
                    // [self getPlayerJSWithCallback:^{
                    //     dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                    //         NSLog(@"done getting player js");
                    //         // TRJSAnalyzer *jsAnalyzer = [[TRJSAnalyzer alloc] init];
                    //         // [jsAnalyzer parseScript:self.playerJS];
                    //     });
                    // }];

                    [self startFetchingIntegrityTokenForPOTokenWithCallback:^(NSString *botguardResponse) {
                        // - (void)fetchJNNPOChallengeWithMethod:(NSString *)method 
                        //                 body:(NSDictionary *)body 
                        //                 callback:(void (^)(NSDictionary *response, NSError *error))callback 
                        //                  auth:(GTMOAuth2Authentication *)auth {
                        [self fetchJNNPOChallengeWithMethod:@"GenerateIT" body:@{
                            @"request_key": @"O43z0dpjhgX20SCx4KAo", // copy paste broke, hope i typed this in right lol
                            @"botguard_response": botguardResponse
                        } callback:^(NSDictionary *response, NSError *error) {
                            if (error) {
                                if (self.errorAlert) self.errorAlert([NSString stringWithFormat:@"botguard: GenerateIT request failed (%lu chars sent) -> %@", (unsigned long)[botguardResponse length], error]);
                                NSLog(@"An error occured while fetching the integrity token -> %@", error);
                                // self.errorAlert(@"an error occured while fetching integrity token, videos might not play.");
                                self.isPOTokenEngineStarting = NO;
                                return;
                            }

                            if (response[@"integrityToken"]) {
                                if (self.errorAlert) self.errorAlert([NSString stringWithFormat:@"botguard: identity variant %d produced an integrity token!", TRBVariant]);
                                self.integrityToken = response[@"integrityToken"];
                                self.integrityTokenExpiration = [NSDate dateWithTimeIntervalSinceNow:[(NSNumber*)response[@"estimatedTtlSecs"] intValue]];
                                self.integrityTokenShouldProbablyRenew = [NSDate dateWithTimeIntervalSinceNow:[(NSNumber*)response[@"estimatedTtlSecs"] intValue]*0.8];
                                [self startPOTokenMinterWithIntegrityToken:self.integrityToken callback:^{}];
                            } else {
                                if ([response[@"websafeFallbackToken"] isKindOfClass:[NSString class]] && [response[@"websafeFallbackToken"] length]) {
                                    [TRWebsafeFallbackToken release];
                                    TRWebsafeFallbackToken = [response[@"websafeFallbackToken"] copy];
                                }
                                if (self.errorAlert) self.errorAlert([NSString stringWithFormat:@"botguard challenge failed! videos might not play. (identity variant %d)", TRBVariant]);
                                if (0 && TRBVariant < 3) { // identity experiment (2.0.412): no variant helped, off
                                    TRBVariant++;
                                    if (self.errorAlert) self.errorAlert([NSString stringWithFormat:@"botguard: retrying as identity variant %d", TRBVariant]);
                                    dispatch_async(dispatch_get_main_queue(), ^{
                                        [self.webView removeFromSuperview];
                                        self.webView = nil;
                                        self.isWebViewReady = NO;
                                        self.isNSigReady = NO;
                                        self.ytCfg = nil;
                                        @synchronized ([TRPOTokenSolver class]) { [TRLastStart release]; TRLastStart = nil; }
                                        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{ [self setupPOTokenGenerationWithAuth:nil]; });
                                    });
                                    return;
                                }
                                NSLog(@"missing integrity token!!!");
                                {
                                    NSString *br = botguardResponse ?: @"";
                                    NSString *head = [br length] > 120 ? [br substringToIndex:120] : br;
                                    NSString *tail = [br length] > 60 ? [br substringFromIndex:[br length] - 60] : @"";
                                    NSString *jslog = [self.webView stringByEvaluatingJavaScriptFromString:@"(document.getElementById('a')||{}).innerText||''"] ?: @"";
                                    if ([jslog length] > 700) jslog = [jslog substringFromIndex:[jslog length] - 700];
                                    if (self.errorAlert) self.errorAlert([NSString stringWithFormat:@"botguard: response head=[%@] tail=[%@] webview log=[%@]", head, tail, jslog]);
                                }
                                NSString *d = [response description]; if (self.errorAlert) self.errorAlert([NSString stringWithFormat:@"botguard: GenerateIT answered (botguard response %lu chars): %@", (unsigned long)[botguardResponse length], [d length] > 400 ? [d substringToIndex:400] : d]);
                            }
                        } auth:nil];
                    }];
                }];
            } auth:nil isStudio:NO];            
        }];
    };
}

@end