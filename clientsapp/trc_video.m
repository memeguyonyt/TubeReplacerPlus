// trc_video.m - get_video_info, the old watch page, timedtext and the app specific backends
#import "trc.h"

static NSDictionary *TRCReply(NSInteger status, NSString *type, NSString *body) {
    return @{ @"status": @(status), @"type": type, @"body": [body dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data] };
}

static NSString *const kMP4Type = @"video/mp4; codecs=\"avc1.42001E, mp4a.40.2\"";

// every quality the video has (up to 1080p), best first: 360p is the plain stream, the others local HLS streams of that height
static NSArray *TRCQualities(NSDictionary *s) {
    static NSArray *all = nil;
    if (!all) all = [@[ @[@1080, @37, @"hd1080", @"1920x1080"], @[@720, @22, @"hd720", @"1280x720"], @[@480, @59, @"large", @"854x480"],
                        @[@360, @18, @"medium", @"640x360"], @[@240, @36, @"small", @"426x240"], @[@144, @17, @"tiny", @"256x144"] ] retain];
    int maxh = [s[@"maxh"] intValue] ?: 720;
    NSMutableArray *o = [NSMutableArray array];
    for (NSArray *q in all) if ([q[0] intValue] <= MAX(maxh, 360)) [o addObject:q];
    return o;
}
static NSString *TRCFmtList(NSDictionary *s) {
    NSMutableArray *o = [NSMutableArray array];
    for (NSArray *q in TRCQualities(s)) [o addObject:[NSString stringWithFormat:@"%@/%@/9/0/115", q[1], q[3]]];
    return [o componentsJoinedByString:@","];
}
static NSString *TRCStreamMap(NSString *vid, NSDictionary *s) {
    // ProTube takes the plain type (as the TubeRepair server sends it); the codec list is for the clients that check it
    NSString *type = [[[NSBundle mainBundle] bundleIdentifier] hasPrefix:@"de.j-gessner."] ? @"video/mp4" : kMP4Type;
    if (s[@"hls"]) // a live stream (or only the iOS client's stream list): the one entry
        return [NSString stringWithFormat:@"url=%@&itag=18&type=%@&quality=medium&fallback_host=r1.googlevideo.com", TRCURLEncode(s[@"hls"]), TRCURLEncode(type)];
    NSMutableArray *all = [NSMutableArray array];
    for (NSArray *q in TRCQualities(s)) {
        int h = [q[0] intValue];
        NSString *route = TRCRouteURLFor(vid, h, [q[1] intValue]);
        if (route) [all addObject:[NSString stringWithFormat:@"url=%@&itag=%@&type=%@&quality=%@&fallback_host=r1.googlevideo.com", TRCURLEncode(route), q[1], TRCURLEncode(type), q[2]]];
    }
    return [all componentsJoinedByString:@","];
}

NSDictionary *TRCHandleVideoInfo(NSURL *url) {
    NSDictionary *q = TRCQueryOf(url, nil);
    NSString *vid = q[@"video_id"] ?: q[@"vid"];
    if (![vid length]) return TRCReply(200, @"application/x-www-form-urlencoded", @"status=fail&errorcode=2&reason=Invalid+parameters.");
    TRCLog(@"get_video_info %@", vid);
    NSDictionary *s = TRCStreamFor(vid);
    NSString *route = s[@"hls"] ?: ((s[@"url"] || s[@"local"]) ? TRCRouteURL(vid) : nil);
    if (!route) {
        NSString *why = s[@"error"] ?: @"This video is not available.";
        return TRCReply(200, @"application/x-www-form-urlencoded", [NSString stringWithFormat:@"status=fail&errorcode=150&reason=%@", TRCURLEncode(why)]);
    }
    NSMutableString *o = [NSMutableString string];
    [o appendFormat:@"status=ok&video_id=%@", vid];
    [o appendFormat:@"&title=%@&author=%@", TRCURLEncode(s[@"title"]), TRCURLEncode(s[@"author"])];
    [o appendFormat:@"&length_seconds=%@&view_count=%@&avg_rating=5.0", s[@"seconds"], s[@"views"]];
    [o appendFormat:@"&thumbnail_url=%@&iurl=%@", TRCURLEncode(TRCThumb(vid, @"default")), TRCURLEncode(TRCThumb(vid, @"hqdefault"))];
    NSArray *kw = s[@"keywords"];
    if ([kw count]) [o appendFormat:@"&keywords=%@", TRCURLEncode([kw componentsJoinedByString:@","])];
    [o appendFormat:@"&url_encoded_fmt_stream_map=%@", TRCURLEncode(TRCStreamMap(vid, s))];
    if (s[@"hls"]) [o appendFormat:@"&hlsvp=%@&live_playback=1&ptk=trc&livestream=1", TRCURLEncode(s[@"hls"])];
    [o appendFormat:@"&fmt_list=%@", TRCURLEncode(TRCFmtList(s))];
    [o appendString:@"&allow_embed=1&use_cipher_signature=False&no_get_video_log=1&token=trc&plid=trc"];
    TRCLog(@"get_video_info reply: %@", [o length] > 900 ? [o substringToIndex:900] : o);
    return TRCReply(200, @"application/x-www-form-urlencoded", o);
}

NSDictionary *TRCHandleGetVideo(NSURL *url) {
    NSString *vid = TRCQueryOf(url, nil)[@"video_id"];
    if (![vid length]) return nil;
    NSDictionary *s = TRCStreamFor(vid);
    if (!s[@"url"] && !s[@"hls"] && !s[@"local"]) return TRCReply(404, @"text/plain", s[@"error"] ?: @"not available");
    return @{ @"status": @302, @"type": @"text/plain", @"body": [NSData data], @"location": s[@"hls"] ?: TRCRouteURL(vid) };
}

NSDictionary *TRCHandleWatchPage(NSURL *url) {
    { extern NSString *TRCLastWatchVid; NSString *pv = TRCQueryOf(url, nil)[@"v"]; if (![pv length]) { NSArray *pc = [[url path] componentsSeparatedByString:@"/"]; pv = [pc count] > 2 ? pc[2] : nil; } if ([pv length]) { [TRCLastWatchVid release]; TRCLastWatchVid = [pv copy]; } }
    NSDictionary *q = TRCQueryOf(url, nil);
    NSString *vid = q[@"v"];
    if (![vid length]) { NSArray *c = [[url path] pathComponents]; vid = [c count] > 2 ? c[2] : nil; }
    if (![vid length]) return nil;
    TRCLog(@"watch page %@", vid);
    NSDictionary *s = TRCStreamFor(vid);
    NSString *route = s[@"hls"] ?: ((s[@"url"] || s[@"local"]) ? TRCRouteURL(vid) : nil);
    NSString *title = s[@"title"] ?: @"";
    NSMutableDictionary *args = [NSMutableDictionary dictionary];
    args[@"video_id"] = vid; args[@"t"] = @"trc"; args[@"token"] = @"trc"; args[@"title"] = title; args[@"author"] = s[@"author"] ?: @"";
    args[@"length_seconds"] = [s[@"seconds"] description] ?: @"0"; args[@"view_count"] = [s[@"views"] description] ?: @"0";
    args[@"thumbnail_url"] = TRCThumb(vid, @"default");
    BOOL noMap = [[[NSBundle mainBundle] bundleIdentifier] hasPrefix:@"com.mobixus."]; // these apps decipher a map found in the page with their own (dead) scripts; without it they use get_video_info
    if (route && !noMap) { args[@"url_encoded_fmt_stream_map"] = TRCStreamMap(vid, s); args[@"fmt_list"] = TRCFmtList(s); args[@"adaptive_fmts"] = @""; if (s[@"hls"]) { args[@"hlsvp"] = s[@"hls"]; args[@"live_playback"] = @"1"; } }
    else if (!route) args[@"reason"] = s[@"error"] ?: @"This video is not available.";
    NSString *cfg = TRCJSONString(@{ @"args": args, @"assets": @{}, @"attrs": @{}, @"params": @{}, @"url": @"" });
    cfg = [cfg stringByReplacingOccurrencesOfString:@"</" withString:@"<\\/"];
    NSMutableString *h = [NSMutableString string];
    [h appendFormat:@"<!DOCTYPE html><html><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1,maximum-scale=1\"><meta name=\"title\" content=\"%@\"><title>%@ - YouTube</title></head>", TRCXMLEscape(title), TRCXMLEscape(title)];
    [h appendString:@"<body style=\"margin:0;background:#000;color:#fff;font-family:Helvetica\">"];
    if (route) [h appendFormat:@"<video id=\"movie_player\" src=\"%@\" poster=\"%@\" controls autoplay webkit-playsinline style=\"width:100%%;max-height:100%%\"></video>", TRCXMLEscape(route), TRCXMLEscape(TRCThumb(vid, @"hqdefault"))];
    else [h appendFormat:@"<p style=\"padding:16px\">%@</p>", TRCXMLEscape(s[@"error"] ?: @"This video is not available.")];
    [h appendFormat:@"<script>var ytplayer = ytplayer || {}; ytplayer.config = %@;</script>", cfg];
    if (route && !s[@"hls"]) {
        // the old mobile page kept the stream list in a local-storage write; PlayTube Pro (ILS) and similar clients read the list from this line
        NSString *rj = [[[route stringByReplacingOccurrencesOfString:@"\\" withString:@""] stringByReplacingOccurrencesOfString:@"\"" withString:@""] stringByReplacingOccurrencesOfString:@"<" withString:@"%3C"];
        [h appendFormat:@"<script>var ls={setItem:function(){}};\nls.setItem('PIGGYBACK_DATA', \")]}'{\\\"content\\\":{\\\"video\\\":{\\\"fmt_stream_map\\\":[{\\\"url\\\":\\\"%@\\\",\\\"quality\\\":\\\"medium\\\",\\\"itag\\\":18,\\\"type\\\":\\\"video/mp4\\\"}]}}}\");</script>", rj];
    }
    if (route) [h appendString:@"<script>(function(){var v=document.getElementById('movie_player');if(!v)return;"
        "function L(m){try{var q=new XMLHttpRequest();q.open('GET','http://www.youtube.com/iframe_api?trc_log='+encodeURIComponent(m),true);q.send(null);}catch(e){}}"
        "function P(){try{v.play();}catch(e){}}"
        "['loadstart','loadedmetadata','canplay','playing','pause','ended','stalled','waiting','abort'].forEach(function(n){v.addEventListener(n,function(){L('embed '+n+' t='+v.currentTime);},false);});"
        "v.addEventListener('error',function(){L('embed error code='+(v.error?v.error.code:'?')+' net='+v.networkState);},false);"
        "v.addEventListener('canplay',P,false);document.addEventListener('touchend',P,false);document.addEventListener('click',P,false);"
        "v.playVideo=P;v.pauseVideo=function(){v.pause();};v.stopVideo=function(){v.pause();};v.seekTo=function(t){try{v.currentTime=t;}catch(e){}};"
        "v.getCurrentTime=function(){return v.currentTime||0;};v.getDuration=function(){return v.duration||0;};v.getPlayerState=function(){return v.paused?2:1;};"
        "window.addEventListener('load',function(){L('embed page loaded');P();},false);setTimeout(P,300);})();</script>"];
    [h appendString:@"</body></html>"];
    return TRCReply(200, @"text/html; charset=UTF-8", h);
}


// A YT.Player for the pages that load https://www.youtube.com/iframe_api (the real one needs a browser that is long gone):
// a <video> element whose source is the local stream of the video, resolved through get_video_info.
static NSString *const kIframeShim = @"(function(){if(window.YT&&window.YT.Player&&window.YT.__trc)return;var YT=window.YT=window.YT||{};YT.__trc=1;YT.loaded=1;"
"YT.ready=function(f){setTimeout(f,0);};YT.PlayerState={UNSTARTED:-1,ENDED:0,PLAYING:1,PAUSED:2,BUFFERING:3,CUED:5};"
"function L(m){try{var q=new XMLHttpRequest();q.open('GET','http://www.youtube.com/iframe_api?trc_log='+encodeURIComponent(m),true);q.send(null);}catch(e){}}"
"function resolve(id,cb){var x=new XMLHttpRequest();x.open('GET','http://www.youtube.com/get_video_info?video_id='+encodeURIComponent(id),true);"
"x.onreadystatechange=function(){if(x.readyState!==4)return;var t=x.responseText||'';function g(s,k){var m=new RegExp('(?:^|&)'+k+'=([^&]*)').exec(s);return m?decodeURIComponent(m[1].replace(/\\+/g,' ')):null;}"
"if(g(t,'status')!=='ok'){L('info status='+g(t,'status')+' http='+x.status+' len='+t.length);cb(null);return;}var map=g(t,'url_encoded_fmt_stream_map')||'';var u=g(map.split(',')[0],'url');L('resolved '+id+' -> '+u);cb(u);};"
"try{x.send(null);}catch(e){L('xhr threw '+e);cb(null);}}"
"YT.Player=function(el,o){var self=this,host=typeof el==='string'?document.getElementById(el):el,ev=(o&&o.events)||{},state=-1,v=document.createElement('video');"
"v.setAttribute('webkit-playsinline','');v.setAttribute('controls','controls');v.style.width=(o&&o.width?o.width+'px':'100%');v.style.height=(o&&o.height?o.height+'px':'100%');v.style.background='#000';"
"if(host){host.innerHTML='';host.appendChild(v);}this.__v=v;"
"function fire(n,d){var f=ev[n];if(typeof f==='string')f=window[f];if(typeof f==='function'){try{f({target:self,data:d===undefined?null:d});}catch(e){}}}"
"function set(s){state=s;fire('onStateChange',s);}"
"v.addEventListener('loadstart',function(){set(3);},false);v.addEventListener('waiting',function(){set(3);},false);v.addEventListener('playing',function(){set(1);},false);"
"v.addEventListener('pause',function(){if(!v.ended)set(2);},false);v.addEventListener('ended',function(){set(0);},false);"
"v.addEventListener('error',function(){L('video error code='+(v.error?v.error.code:'?')+' src='+v.src);fire('onError',5);},false);v.addEventListener('loadedmetadata',function(){L('metadata dur='+v.duration);},false);"
"function load(a,st,play){var id=(a&&typeof a==='object')?a.videoId:a;st=(a&&typeof a==='object')?a.startSeconds:st;resolve(id,function(u){if(!u){L('no url for '+id);fire('onError',150);return;}"
"v.src=u;v.load();if(st){var h=function(){try{v.currentTime=st;}catch(e){}v.removeEventListener('loadedmetadata',h,false);};v.addEventListener('loadedmetadata',h,false);}"
"if(play){try{v.play();}catch(e){}}else{state=5;fire('onStateChange',5);}});}"
"this.loadVideoById=function(a,s){load(a,s,true);};this.cueVideoById=function(a,s){load(a,s,false);};"
"this.loadVideoByUrl=this.loadVideoById;this.cueVideoByUrl=this.cueVideoById;"
"this.playVideo=function(){try{v.play();}catch(e){}};this.pauseVideo=function(){v.pause();};this.stopVideo=function(){v.pause();try{v.removeAttribute('src');v.load();}catch(e){}state=-1;};"
"this.seekTo=function(t){try{v.currentTime=t;}catch(e){}};this.getCurrentTime=function(){return v.currentTime||0;};this.getDuration=function(){return v.duration||0;};"
"this.getPlayerState=function(){return state;};this.getVideoLoadedFraction=function(){try{return v.buffered.length?v.buffered.end(v.buffered.length-1)/(v.duration||1):0;}catch(e){return 0;}};"
"this.setSize=function(w,h){v.style.width=w+'px';v.style.height=h+'px';};this.getPlaybackQuality=function(){return 'medium';};this.setPlaybackQuality=function(){};"
"this.getAvailableQualityLevels=function(){return ['medium'];};this.mute=function(){v.muted=true;};this.unMute=function(){v.muted=false;};this.isMuted=function(){return !!v.muted;};"
"this.setVolume=function(x){v.volume=x/100;};this.getVolume=function(){return Math.round((v.volume||1)*100);};this.getIframe=function(){return v;};this.destroy=function(){v.pause();};"
"this.addEventListener=function(n,f){ev[n]=f;};this.getVideoUrl=function(){return v.src;};"
"setTimeout(function(){fire('onReady');var id=o&&(o.videoId||(o.playerVars&&o.playerVars.videoId));if(id)load(id,0,!!(o.playerVars&&o.playerVars.autoplay));},0);};"
"setTimeout(function(){if(typeof window.onYouTubeIframeAPIReady==='function')window.onYouTubeIframeAPIReady();},0);})();";

NSDictionary *TRCHandleIframeApi(NSURL *url) {
    NSString *lg = TRCQueryOf(url, nil)[@"trc_log"];
    if (lg) { TRCLog(@"player: %@", TRCDecodeURL(lg)); return TRCReply(200, @"text/plain", @"ok"); }
    return TRCReply(200, @"application/javascript; charset=UTF-8", kIframeShim);
}

NSDictionary *TRCHandleTimedText(NSURL *url) {
    NSDictionary *q = TRCQueryOf(url, nil);
    NSString *vid = q[@"v"], *type = q[@"type"];
    if (![vid length]) return TRCReply(200, @"text/xml; charset=UTF-8", @"<?xml version=\"1.0\" encoding=\"utf-8\" ?><transcript_list docid=\"0\"/>");
    NSArray *tracks = TRCCaptionTracks(vid);
    if ([type isEqualToString:@"track"]) {
        NSString *lang = q[@"lang"] ?: @"en";
        NSDictionary *pick = nil;
        for (NSDictionary *t in tracks) if ([t[@"lang"] isEqualToString:lang] && (!pick || ![t[@"kind"] length])) pick = t;
        if (!pick) return TRCReply(200, @"text/xml; charset=UTF-8", @"<?xml version=\"1.0\" encoding=\"utf-8\" ?><transcript></transcript>");
        NSString *u = pick[@"url"];
        u = [u rangeOfString:@"fmt="].location == NSNotFound ? [u stringByAppendingString:@"&fmt=srv1"] : u;
        NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:u] cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:15];
        [NSURLProtocol setProperty:@YES forKey:@"TRCSkip" inRequest:r];
        NSData *d = [NSURLConnection sendSynchronousRequest:r returningResponse:NULL error:NULL];
        NSString *s = d ? [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] autorelease] : nil;
        if (![s length] || [s rangeOfString:@"<transcript"].location == NSNotFound) s = @"<?xml version=\"1.0\" encoding=\"utf-8\" ?><transcript></transcript>";
        return TRCReply(200, @"text/xml; charset=UTF-8", s);
    }
    NSMutableString *o = [NSMutableString stringWithString:@"<?xml version=\"1.0\" encoding=\"utf-8\" ?><transcript_list docid=\"1\">"];
    int i = 0;
    for (NSDictionary *t in tracks) {
        [o appendFormat:@"<track id=\"%d\" name=\"%@\" lang_code=\"%@\" lang_original=\"%@\" lang_translated=\"%@\" lang_default=\"%@\"/>", i, TRCXMLEscape([t[@"kind"] length] ? @"" : t[@"name"]), t[@"lang"], TRCXMLEscape(t[@"name"]), TRCXMLEscape(t[@"name"]), i == 0 ? @"true" : @"false"];
        i++;
    }
    [o appendString:@"</transcript_list>"];
    return TRCReply(200, @"text/xml; charset=UTF-8", o);
}

#pragma mark - app specific backends

static NSString *TRCClock(long long s) { return s >= 3600 ? [NSString stringWithFormat:@"%lld:%02lld:%02lld", s / 3600, (s % 3600) / 60, s % 60] : [NSString stringWithFormat:@"%lld:%02lld", s / 60, s % 60]; }

static NSDictionary *TRCASMX(NSString *json) {   // an ASP.NET web service answers a string as <string xmlns="http://tempuri.org/">...</string>
    return TRCReply(200, @"text/xml; charset=utf-8", [NSString stringWithFormat:@"<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<string>%@</string>", json]);
}

NSDictionary *TRCHandleCustom(NSURL *url, NSString *method, NSData *body) {
    NSString *host = [[url host] lowercaseString], *path = [url path] ?: @"";
    NSDictionary *q = TRCQueryOf(url, body);
    if ([host isEqualToString:@"www.google.com"] && [path hasPrefix:@"/youtube/accounts/applelogin"]) {
        // MiTube signs in like the Apple YouTube app: applelogin1 hands out a challenge, applelogin2 (the signed answer) a login token
        TRCLog(@"apple login %@ body=%@", path, [[[NSString alloc] initWithData:body ?: [NSData data] encoding:NSUTF8StringEncoding] autorelease]);
        if ([path hasSuffix:@"1"]) return TRCReply(200, @"text/plain; charset=utf-8", @"r1=trcchallenge0123456789\n");
        return TRCReply(200, @"text/plain; charset=utf-8", @"auth=trc.applelogin\nAuth=trc.applelogin\nSID=trc\nLSID=trc\n");
    }
    if ([host hasSuffix:@"mobixus.com"]) {
        // iVideo / NetTube: their own control server (dead). The apps only need the "control" answer (stamps equal to nothing newer, country) to run on their bundled settings.
        NSString *bs = [[[NSString alloc] initWithData:body ?: [NSData data] encoding:NSUTF8StringEncoding] autorelease] ?: @"";
        TRCLog(@"mobixus %@ body=%@", path, [bs length] > 200 ? [bs substringToIndex:200] : bs);
        NSString *dec = [[bs stringByReplacingOccurrencesOfString:@"+" withString:@" "] stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding] ?: bs;
        if ([dec rangeOfString:@"\"control\""].location != NSNotFound || [dec rangeOfString:@"action=control"].location != NSNotFound)
            return TRCReply(200, @"application/json; charset=utf-8", @"{\"code\":0,\"adTs\":0,\"dpTs\":0,\"jpTs\":0,\"jp2Ts\":0,\"ytTs\":0,\"lpTs\":0,\"cc\":true,\"ccode\":\"us\"}");
        return TRCReply(200, @"application/json; charset=utf-8", @"{\"code\":0}");
    }
    if ([host hasSuffix:@"ilegendsoft.com"]) {
        // the app falls back to its built-in defaults when these cannot be reached
        TRCLog(@"ilegendsoft %@", [url absoluteString]);
        return TRCReply(404, @"text/plain; charset=utf-8", @"not found");
    }
    if ([host isEqualToString:@"featureswitch1.appspot.com"]) {
        // MyTube 1.1 reads its feature switches (SBFS.plist) from here with a synchronous request on the launch path; hand out the same values the app ships with
        TRCLog(@"featureswitch %@", [url absoluteString]);
        return TRCReply(200, @"text/xml; charset=utf-8", @"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n<plist version=\"1.0\"><dict><key>SBReviewMode</key><integer>2</integer><key>SBScreenshotOn</key><true/><key>SBYTBOn</key><true/></dict></plist>\n");
    }
    if ([host isEqualToString:@"ytburlretriever.appspot.com"]) {
        // remote media-url helper of MyTube 1.1: report failure at once, the app resolves videos locally from get_video_info
        TRCLog(@"ytburlretriever %@", [url absoluteString]);
        return TRCReply(404, @"application/json; charset=utf-8", @"{\"success\":false,\"message\":\"unavailable\"}");
    }
    if ([host isEqualToString:@"213.8.5.154"] || [host hasSuffix:@"tfsiphoneapps.com"]) {
        // answer at once instead of letting the launch wait for a server that is gone
        TRCLog(@"tfsiphoneapps %@", [url absoluteString]);
        if ([path rangeOfString:@"GetLocation"].location != NSNotFound) return TRCReply(200, @"text/plain; charset=utf-8", @"US");
        return TRCReply(404, @"text/plain; charset=utf-8", @"not found");
    }
    if ([host hasSuffix:@"codebeam.com"]) {
        TRCLog(@"codebeam %@", [url absoluteString]);
        if ([path hasSuffix:@"/SubCategories_Select"]) {
            NSMutableArray *a = [NSMutableArray array];
            for (NSString *n in @[ @"Skateboarding", @"Snowboarding", @"Surfing", @"Motocross", @"BMX", @"Parkour", @"Skydiving", @"Wakeboarding", @"Rock Climbing", @"Mountain Biking", @"Skiing", @"Kayaking", @"Base Jumping", @"Wingsuit", @"Street Luge", @"Freerunning" ])
                [a addObject:@{ @"SubCategoryID": TRCURLEncode(n), @"SubCatWithCount": n }];
            return TRCASMX(TRCJSONString(a));
        }
        if ([path hasSuffix:@"/GetVideos"]) {
            NSString *sub = TRCDecodeURL(q[@"SubCategoryID"] ?: @"");
            if ([sub integerValue] > 0 && [[NSString stringWithFormat:@"%ld", (long)[sub integerValue]] isEqualToString:sub]) sub = @"";
            NSString *terms = q[@"SearchTerms"] ?: @"";
            NSString *query = [[NSString stringWithFormat:@"%@ %@", sub, terms] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if (![query length]) query = @"extreme sports";
            else if (![terms length]) query = [query stringByAppendingString:@" extreme"];
            NSInteger page = [q[@"PageIndex"] integerValue], size = [q[@"PageSize"] integerValue] ?: 20;
            if (page < 1) page = 1;
            BOOL more = NO;
            NSArray *r = TRCSearch(query, @"video", 0, (page - 1) * size + 1, size, &more);
            NSMutableArray *a = [NSMutableArray array];
            for (NSDictionary *v in r)
                [a addObject:@{ @"YouTubeID": v[@"id"] ?: @"", @"YouTubeTitle": v[@"title"] ?: @"", @"YoutubeDescription": v[@"desc"] ?: v[@"author"] ?: @"", @"YoutubeDuration": TRCClock([v[@"duration"] longLongValue]),
                                @"YoutubeThumbnailURL": TRCThumb(v[@"id"], @"default"), @"YoutubeRatingRounded": @4, @"TotalPages": @(page + (more ? 5 : 0)), @"TotalRecords": @((page - 1) * size + (NSInteger)[r count] + (more ? 100 : 0)) }];
            return TRCASMX(TRCJSONString(a));
        }
        return TRCASMX(@"OK");   // TrackSearchTerms, UpdateVideoCount
    }
    if ([host hasSuffix:@"creativeapis.com"] && [path rangeOfString:@"_split.php"].location != NSNotFound) {
        TRCLog(@"split strings %@", [url absoluteString]);
        NSString *js = TRCJSONString(@{ @"firstSplitString": @"\"url_encoded_fmt_stream_map\":\"", @"secondSplitString": @"\"", @"status": @"ok", @"success": @YES });
        return TRCReply(200, @"application/json", js);
    }
    return nil;
}
