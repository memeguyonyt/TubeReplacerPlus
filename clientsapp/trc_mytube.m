// trc_mytube.m - MyTube 1.1 (com.netpowerapps.clx.youtuber)
// The app turns a get_video_info answer into its stream list by running getYouTubeUrl.js in a web view. The script was never part of the install:
// the app expected to download it from its (dead) server, so no video could be resolved and every play stayed on the spinner.
// The script lives at <Library>/getYouTubeUrl.js (the app looks there first, then in its bundle).
// Contract (from the app): "$$videoInfo" is replaced by the get_video_info text, the script returns "url;sig;type,WxH,tag||url;sig;type,WxH,tag||...".
#import "trc.h"

static NSString *const kScript =
@"(function(){\n"
@"function d(s){try{return decodeURIComponent(String(s).replace(/\\+/g,' '));}catch(e){return String(s);}}\n"
@"function parse(q){var o={},p=String(q).split('&');for(var i=0;i<p.length;i++){var k=p[i].indexOf('=');if(k>0)o[d(p[i].substring(0,k))]=d(p[i].substring(k+1));}return o;}\n"
@"var info=parse('$$videoInfo');\n"
@"var map=info['url_encoded_fmt_stream_map']||'';\n"
@"var sizes={'5':[400,240],'13':[176,144],'17':[176,144],'18':[640,360],'22':[1280,720],'34':[640,360],'35':[854,480],'36':[320,240],'37':[1920,1080],'38':[4096,3072],'43':[640,360],'44':[854,480],'45':[1280,720]};\n"
@"var out=[],ents=map.split(',');\n"
@"for(var i=0;i<ents.length;i++){\n"
@"var e=parse(ents[i]);if(!e.url)continue;\n"
@"var sz=sizes[e.itag]||[640,360];\n"
@"var t=(e.type||'video/mp4').toLowerCase();\n"
@"var ty=t.indexOf('webm')>=0?'WebM(VP8)':'MP4(H.264)';\n"
@"out.push(e.url+';'+(e.sig||e.signature||'0')+';'+ty+','+sz[0]+'x'+sz[1]+',trc');\n"
@"}\n"
@"return out.join('||');\n"
@"})()";

__attribute__((constructor)) static void TRCMyTubeInit(void) {
    @autoreleasepool {
        if (![[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.netpowerapps.clx.youtuber"]) return;
        NSArray *d = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES);
        if (![d count]) return;
        NSString *path = [d[0] stringByAppendingPathComponent:@"getYouTubeUrl.js"];
        NSString *cur = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
        if ([cur isEqualToString:kScript]) return;
        NSError *err = nil;
        BOOL ok = [kScript writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&err];
        TRCLog(@"mytube: stream script %@ (%@)", ok ? @"written" : @"NOT written", ok ? path : err);
    }
}
