#include <sys/select.h>
#include <unistd.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <sys/socket.h>
#import "TRMuxer.h"
#import <objc/runtime.h>
#import "lib/cocoahttpserver/HTTPServer.h"
#import "lib/cocoahttpserver/HTTPConnection.h"
#import "lib/cocoahttpserver/HTTPResponse.h"
#include <stdarg.h>

#pragma mark - byte helpers

// a block kept past the call (iOS 3: the literal has no class to answer -copy, see classicapp/legacy.h)
#ifdef TR_LEGACY_IOS3
#define TRMXBlockCopy(b) ((__typeof__(b))TRBlockCopyImpl((const void *)(b)))
#else
#define TRMXBlockCopy(b) [b copy]
#endif
#ifdef TR_HAVE_TLS
#import "common/tls/TRTLS.h"
#endif
// a request through the tweak's own TLS where it is built in, else the system's networking
static NSData *TRMXSend(NSURLRequest *r, NSInteger *code) {
#ifdef TR_HAVE_TLS
    if (TRTLSAvailable() && [[[[r URL] scheme] lowercaseString] isEqualToString:@"https"]) {
        NSData *d = TRTLSSendRequest(r, code);
        if (d) return d;
    }
#endif
    NSHTTPURLResponse *resp = nil;
    NSData *d = [NSURLConnection sendSynchronousRequest:r returningResponse:&resp error:nil];
    if (code) *code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? [resp statusCode] : 0;
    return d;
}
static uint32_t RD32(const uint8_t *p) { return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3]; }
static uint64_t RD64(const uint8_t *p) { return ((uint64_t)RD32(p) << 32) | RD32(p + 4); }
static void W16(NSMutableData *d, uint16_t v) { uint8_t b[2] = { v >> 8, v }; [d appendBytes:b length:2]; }
static void W32(NSMutableData *d, uint32_t v) { uint8_t b[4] = { v >> 24, v >> 16, v >> 8, v }; [d appendBytes:b length:4]; }
static void WZ(NSMutableData *d, NSUInteger n) { [d increaseLengthBy:n]; }

static NSData *MkBox(const char *type, NSData *payload) {
    NSMutableData *d = [NSMutableData dataWithCapacity:[payload length] + 8];
    W32(d, (uint32_t)([payload length] + 8));
    [d appendBytes:type length:4];
    if (payload) [d appendData:payload];
    return d;
}

static NSData *Cat(NSData *first, ...) {
    NSMutableData *d = [NSMutableData data];
    va_list ap; va_start(ap, first);
    for (NSData *x = first; x; x = va_arg(ap, NSData *)) [d appendData:x];
    va_end(ap);
    return d;
}

// payload of the first child box of that type
static NSData *FindBox(NSData *d, const char *type) {
    const uint8_t *p = [d bytes]; size_t n = [d length], pos = 0;
    while (pos + 8 <= n) {
        uint64_t s = RD32(p + pos); size_t hdr = 8;
        if (s == 1) { if (pos + 16 > n) break; s = RD64(p + pos + 8); hdr = 16; }
        else if (s == 0) s = n - pos;
        if (s < hdr || pos + s > n) break;
        if (!memcmp(p + pos + 4, type, 4)) return [d subdataWithRange:NSMakeRange(pos + hdr, (NSUInteger)(s - hdr))];
        pos += (size_t)s;
    }
    return nil;
}

static NSArray *FindBoxes(NSData *d, const char *type) {
    NSMutableArray *out = [NSMutableArray array];
    const uint8_t *p = [d bytes]; size_t n = [d length], pos = 0;
    while (pos + 8 <= n) {
        uint64_t s = RD32(p + pos); size_t hdr = 8;
        if (s == 1) { if (pos + 16 > n) break; s = RD64(p + pos + 8); hdr = 16; }
        else if (s == 0) s = n - pos;
        if (s < hdr || pos + s > n) break;
        if (!memcmp(p + pos + 4, type, 4)) [out addObject:[d subdataWithRange:NSMakeRange(pos + hdr, (NSUInteger)(s - hdr))]];
        pos += (size_t)s;
    }
    return out;
}

static NSData *RangeGET(NSString *url, NSString *ua, uint64_t start, uint64_t end, NSInteger *code) {
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20.0];
    if ([ua length]) [req setValue:ua forHTTPHeaderField:@"User-Agent"];
    [req setValue:[NSString stringWithFormat:@"bytes=%llu-%llu", start, end] forHTTPHeaderField:@"Range"];
    NSHTTPURLResponse *resp = nil;
    NSData *d = [NSURLConnection sendSynchronousRequest:req returningResponse:&resp error:nil];
    if (code) *code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? [resp statusCode] : 0;
    return d;
}

#pragma mark - model

typedef struct { uint64_t off; uint32_t size, dur; int32_t cto; uint8_t sync; } TRSample;
typedef struct { uint8_t track; uint32_t first, count; uint64_t src; uint32_t size; double start; uint64_t out; } TRChunk;

@interface TRMuxTrack : NSObject {
@public
    NSString *url, *path;
    NSData *tkhd, *hdlr, *mhd, *dinf, *stsd;
    const char *mhdType;
    uint32_t timescale;
    NSMutableData *samples;
    uint64_t nsamples, duration, srcEnd;
    BOOL hasCto, negCto, allSync;
    int32_t minCto;
    NSMutableData *chunkOffsets; // uint64 mdat-relative, per chunk of this track in order
    NSMutableData *chunkCounts;  // uint32 samples per chunk
}
@end
@implementation TRMuxTrack
- (void)dealloc { [url release]; [path release]; [tkhd release]; [hdlr release]; [mhd release]; [dinf release]; [stsd release]; [samples release]; [chunkOffsets release]; [chunkCounts release]; [super dealloc]; }
@end

@interface TRMuxPlan : NSObject {
@public
    NSData *header;
    TRChunk *chunks;
    NSUInteger nchunks;
    uint64_t total;
    NSString *urls[2];
    NSString *paths[2];
    NSString *ua;
    uint64_t srcEnd[2];
}
@end
@implementation TRMuxPlan
- (void)dealloc {
    for (int i = 0; i < 2; i++) if (paths[i]) [[NSFileManager defaultManager] removeItemAtPath:paths[i] error:nil];
    [header release]; free(chunks); [urls[0] release]; [urls[1] release]; [paths[0] release]; [paths[1] release]; [ua release]; [super dealloc];
}
@end

#pragma mark - fragment header parsing

// Returns YES when parsed; *need is set to the number of bytes required when the header was cut off.
static BOOL ParseFragment(NSData *hdr, uint64_t fragOff, NSMutableData *out, uint64_t *need) {
    const uint8_t *p = [hdr bytes]; size_t n = [hdr length], pos = 0;
    while (pos + 8 <= n) {
        uint64_t s = RD32(p + pos);
        if (s < 8) return NO;
        if (!memcmp(p + pos + 4, "moof", 4)) {
            if (pos + s > n) { *need = pos + s; return NO; }
            NSData *moof = [hdr subdataWithRange:NSMakeRange(pos + 8, (NSUInteger)s - 8)];
            for (NSData *traf in FindBoxes(moof, "traf")) {
                NSData *tfhd = FindBox(traf, "tfhd");
                if ([tfhd length] < 8) return NO;
                const uint8_t *t = [tfhd bytes];
                uint32_t tf = RD32(t) & 0xFFFFFF;
                size_t q = 8;
                uint64_t base = fragOff + pos; // default-base-is-moof (moof starts the fragment)
                uint32_t defDur = 0, defSize = 0, defFlags = 0;
                if (tf & 1) { base = RD64(t + q); q += 8; }
                if (tf & 2) q += 4;
                if (tf & 8) { defDur = RD32(t + q); q += 4; }
                if (tf & 0x10) { defSize = RD32(t + q); q += 4; }
                if (tf & 0x20) { defFlags = RD32(t + q); q += 4; }
                uint64_t next = base;
                BOOL haveNext = NO;
                for (NSData *trun in FindBoxes(traf, "trun")) {
                    const uint8_t *r = [trun bytes];
                    if ([trun length] < 8) return NO;
                    uint32_t verFlags = RD32(r), rf = verFlags & 0xFFFFFF, ver = verFlags >> 24;
                    uint32_t count = RD32(r + 4);
                    size_t o = 8;
                    uint64_t cur = next;
                    if (rf & 1) { int32_t dof = (int32_t)RD32(r + o); o += 4; cur = base + (int64_t)dof; }
                    else if (!haveNext) cur = base;
                    uint32_t firstFlags = defFlags; BOOL hasFirst = NO;
                    if (rf & 4) { firstFlags = RD32(r + o); o += 4; hasFirst = YES; }
                    for (uint32_t i = 0; i < count; i++) {
                        TRSample s2; memset(&s2, 0, sizeof s2);
                        s2.dur = defDur; s2.size = defSize;
                        uint32_t fl = (i == 0 && hasFirst) ? firstFlags : defFlags;
                        if (rf & 0x100) { if (o + 4 > [trun length]) return NO; s2.dur = RD32(r + o); o += 4; }
                        if (rf & 0x200) { if (o + 4 > [trun length]) return NO; s2.size = RD32(r + o); o += 4; }
                        if (rf & 0x400) { if (o + 4 > [trun length]) return NO; fl = RD32(r + o); o += 4; }
                        if (rf & 0x800) { if (o + 4 > [trun length]) return NO; uint32_t c = RD32(r + o); o += 4; s2.cto = ver == 0 ? (int32_t)c : (int32_t)c; }
                        s2.sync = (fl & 0x10000) ? 0 : 1;
                        s2.off = cur;
                        cur += s2.size;
                        [out appendBytes:&s2 length:sizeof s2];
                    }
                    next = cur; haveNext = YES;
                }
            }
            return YES;
        }
        pos += (size_t)s;
    }
    *need = 0;
    return NO;
}

static TRMuxTrack *LoadTrack(NSDictionary *fmt, NSString *ua, NSString **why) {
    NSString *url = fmt[@"url"];
    NSDictionary *ir = fmt[@"initRange"], *xr = fmt[@"indexRange"];
    if (![url length] || ![ir isKindOfClass:[NSDictionary class]] || ![xr isKindOfClass:[NSDictionary class]]) { *why = @"no ranges"; return nil; }
    uint64_t is = [ir[@"start"] longLongValue], ie = [ir[@"end"] longLongValue], xs = [xr[@"start"] longLongValue], xe = [xr[@"end"] longLongValue];
    NSInteger code = 0;
    NSData *head = RangeGET(url, ua, is, xe, &code);
    if (code != 200 && code != 206) { *why = [NSString stringWithFormat:@"init http %ld", (long)code]; return nil; }
    if ([head length] < xe - is + 1) { *why = @"short init"; return nil; }
    NSData *initData = [head subdataWithRange:NSMakeRange(0, (NSUInteger)(ie - is + 1))];
    NSData *sidxData = [head subdataWithRange:NSMakeRange((NSUInteger)(xs - is), (NSUInteger)(xe - xs + 1))];

    TRMuxTrack *t = [[[TRMuxTrack alloc] init] autorelease];
    NSData *moov = FindBox(initData, "moov"), *trak = FindBox(moov, "trak"), *mdia = FindBox(trak, "mdia");
    NSData *mdhd = FindBox(mdia, "mdhd"), *minf = FindBox(mdia, "minf"), *stbl = FindBox(minf, "stbl");
    t->tkhd = [FindBox(trak, "tkhd") retain];
    t->hdlr = [FindBox(mdia, "hdlr") retain];
    t->dinf = [FindBox(minf, "dinf") retain];
    t->stsd = [FindBox(stbl, "stsd") retain];
    NSData *vmhd = FindBox(minf, "vmhd"), *smhd = FindBox(minf, "smhd");
    t->mhd = [(vmhd ?: smhd) retain];
    t->mhdType = vmhd ? "vmhd" : "smhd";
    if (!t->tkhd || !t->hdlr || !t->dinf || !t->stsd || !t->mhd || [mdhd length] < 20) { *why = @"unexpected moov"; return nil; }
    const uint8_t *mh = [mdhd bytes];
    t->timescale = mh[0] == 1 ? RD32(mh + 20) : RD32(mh + 12);
    if (!t->timescale) { *why = @"no timescale"; return nil; }
    t->url = [url copy];

    // sidx
    NSData *sidx = FindBox(sidxData, "sidx");
    if ([sidx length] < 24) { *why = @"no sidx"; return nil; }
    const uint8_t *sp = [sidx bytes];
    size_t o = 4 + 4 + 4; // ver/flags, ref id, timescale
    uint64_t firstOffset;
    if (sp[0] == 0) { o += 8; firstOffset = RD32(sp + o - 4); } else { o += 16; firstOffset = RD64(sp + o - 8); }
    o += 2; // reserved
    uint32_t refs = ((uint32_t)sp[o] << 8) | sp[o + 1]; o += 2;
    if (refs == 0 || refs > 1500 || o + (size_t)refs * 12 > [sidx length]) { *why = @"bad sidx"; return nil; }
    uint64_t pos = xe + 1 + firstOffset;
    NSMutableArray *offs = [NSMutableArray array], *sizes = [NSMutableArray array];
    for (uint32_t i = 0; i < refs; i++) {
        uint32_t sz = RD32(sp + o) & 0x7FFFFFFF; o += 12;
        [offs addObject:@(pos)]; [sizes addObject:@(sz)];
        pos += sz;
    }
    t->srcEnd = pos;

    // every fragment's header: its samples' sizes, durations and flags (parallel, small ranges)
    NSMutableArray *results = [NSMutableArray arrayWithCapacity:refs];
    for (uint32_t i = 0; i < refs; i++) [results addObject:[NSNull null]];
    __block NSString *failure = nil;
    dispatch_semaphore_t limit = dispatch_semaphore_create(6);
    dispatch_group_t group = dispatch_group_create();
    dispatch_queue_t q = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
    void (^fetchFrag)(uint32_t) = ^(uint32_t i) {
        uint64_t fo = [offs[i] unsignedLongLongValue]; uint32_t fs = [sizes[i] unsignedIntValue];
        uint64_t want = MIN((uint64_t)fs, 4096ULL);
        NSMutableData *out = [NSMutableData data];
        BOOL ok = NO;
        NSString *err = nil;
        for (int attempt = 0; attempt < 3 && !ok; attempt++) {
            NSInteger c = 0;
            NSData *h = RangeGET(url, ua, fo, fo + want - 1, &c);
            if ((c != 200 && c != 206) || ![h length]) { err = [NSString stringWithFormat:@"fragment %u http %ld", i, (long)c]; continue; }
            uint64_t need = 0;
            [out setLength:0];
            if (ParseFragment(h, fo, out, &need)) { ok = YES; break; }
            err = [NSString stringWithFormat:@"fragment %u unreadable", i];
            if (need > want && need <= fs) want = need;
        }
        @synchronized(results) { if (ok) results[i] = out; else if (!failure) failure = err; }
    };
    // the last fragment first: YouTube cuts links without a PO token off after about a minute
    fetchFrag(refs - 1);
    for (uint32_t i = 0; i + 1 < refs && !failure; i++) {
        dispatch_semaphore_wait(limit, DISPATCH_TIME_FOREVER);
        dispatch_group_async(group, q, ^{ if (!failure) fetchFrag(i); dispatch_semaphore_signal(limit); });
    }
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    dispatch_release(group); dispatch_release(limit);
    if (failure) { *why = failure; return nil; }

    t->samples = [[NSMutableData alloc] init];
    t->allSync = YES; t->minCto = INT32_MAX;
    for (id r in results) {
        if (![r isKindOfClass:[NSData class]]) { *why = @"missing fragment"; return nil; }
        [t->samples appendData:r];
    }
    t->nsamples = [t->samples length] / sizeof(TRSample);
    const TRSample *sm = [t->samples bytes];
    for (uint64_t i = 0; i < t->nsamples; i++) {
        t->duration += sm[i].dur;
        if (sm[i].cto) t->hasCto = YES;
        if (sm[i].cto < 0) t->negCto = YES;
        if (sm[i].cto < t->minCto) t->minCto = sm[i].cto;
        if (!sm[i].sync) t->allSync = NO;
    }
    if (!t->nsamples) { *why = @"no samples"; return nil; }
    return t;
}

#pragma mark - moov

static NSData *BuildTrak(TRMuxTrack *t, int trackID, BOOL video, uint64_t durMs) {
    // tkhd: same as the source but with our id, duration and flags
    NSMutableData *tk = [NSMutableData dataWithData:t->tkhd];
    uint8_t *tp = [tk mutableBytes];
    tp[1] = 0; tp[2] = 0; tp[3] = 3;
    if (tp[0] == 1) { tp[20] = trackID >> 24; tp[21] = trackID >> 16; tp[22] = trackID >> 8; tp[23] = trackID;
        for (int i = 0; i < 8; i++) tp[28 + i] = (uint8_t)(durMs >> (56 - 8 * i)); }
    else { tp[12] = trackID >> 24; tp[13] = trackID >> 16; tp[14] = trackID >> 8; tp[15] = trackID;
        tp[20] = durMs >> 24; tp[21] = durMs >> 16; tp[22] = durMs >> 8; tp[23] = durMs; }

    NSMutableData *mdhd = [NSMutableData data];
    W32(mdhd, 0); W32(mdhd, 0); W32(mdhd, 0); W32(mdhd, t->timescale); W32(mdhd, (uint32_t)t->duration); W16(mdhd, 0x55C4); W16(mdhd, 0);

    const TRSample *sm = [t->samples bytes];
    NSMutableData *stts = [NSMutableData data]; W32(stts, 0);
    { NSMutableData *e = [NSMutableData data]; uint32_t n = 0;
      for (uint64_t i = 0; i < t->nsamples;) { uint64_t j = i; while (j < t->nsamples && sm[j].dur == sm[i].dur) j++; W32(e, (uint32_t)(j - i)); W32(e, sm[i].dur); n++; i = j; }
      W32(stts, n); [stts appendData:e]; }
    NSData *ctts = nil;
    if (t->hasCto) {
        NSMutableData *c = [NSMutableData data]; W32(c, t->negCto ? 0x01000000 : 0);
        NSMutableData *e = [NSMutableData data]; uint32_t n = 0;
        for (uint64_t i = 0; i < t->nsamples;) { uint64_t j = i; while (j < t->nsamples && sm[j].cto == sm[i].cto) j++; W32(e, (uint32_t)(j - i)); W32(e, (uint32_t)sm[i].cto); n++; i = j; }
        W32(c, n); [c appendData:e]; ctts = MkBox("ctts", c);
    }
    NSData *stss = nil;
    if (!t->allSync) {
        NSMutableData *s = [NSMutableData data]; W32(s, 0);
        NSMutableData *e = [NSMutableData data]; uint32_t n = 0;
        for (uint64_t i = 0; i < t->nsamples; i++) if (sm[i].sync) { W32(e, (uint32_t)(i + 1)); n++; }
        W32(s, n); [s appendData:e]; stss = MkBox("stss", s);
    }
    NSMutableData *stsc = [NSMutableData data]; W32(stsc, 0);
    { NSMutableData *e = [NSMutableData data]; uint32_t n = 0, prev = 0;
      const uint32_t *cc = [t->chunkCounts bytes]; NSUInteger nc = [t->chunkCounts length] / 4;
      for (NSUInteger i = 0; i < nc; i++) { if (cc[i] != prev) { W32(e, (uint32_t)(i + 1)); W32(e, cc[i]); W32(e, 1); n++; prev = cc[i]; } }
      W32(stsc, n); [stsc appendData:e]; }
    NSMutableData *stsz = [NSMutableData data]; W32(stsz, 0); W32(stsz, 0); W32(stsz, (uint32_t)t->nsamples);
    for (uint64_t i = 0; i < t->nsamples; i++) W32(stsz, sm[i].size);
    NSMutableData *stco = [NSMutableData data]; W32(stco, 0);
    { NSUInteger nc = [t->chunkOffsets length] / 8; const uint64_t *co = [t->chunkOffsets bytes]; W32(stco, (uint32_t)nc);
      for (NSUInteger i = 0; i < nc; i++) W32(stco, (uint32_t)co[i]); }

    NSMutableData *stblp = [NSMutableData data];
    [stblp appendData:MkBox("stsd", t->stsd)]; [stblp appendData:MkBox("stts", stts)];
    if (ctts) [stblp appendData:ctts];
    if (stss) [stblp appendData:stss];
    [stblp appendData:MkBox("stsc", stsc)]; [stblp appendData:MkBox("stsz", stsz)]; [stblp appendData:MkBox("stco", stco)];
    NSData *minf = MkBox("minf", Cat(MkBox(t->mhdType, t->mhd), MkBox("dinf", t->dinf), MkBox("stbl", stblp), nil));
    NSData *mdia = MkBox("mdia", Cat(MkBox("mdhd", mdhd), MkBox("hdlr", t->hdlr), minf, nil));
    NSData *edts = nil;
    if (video && t->minCto > 0) {
        NSMutableData *el = [NSMutableData data]; W32(el, 0); W32(el, 1); W32(el, (uint32_t)durMs); W32(el, (uint32_t)t->minCto); W16(el, 1); W16(el, 0);
        edts = MkBox("edts", MkBox("elst", el));
    }
    return MkBox("trak", Cat(MkBox("tkhd", tk), edts ?: [NSData data], mdia, nil));
}

static NSData *BuildMoov(TRMuxTrack *v, TRMuxTrack *a, uint64_t durMs) {
    NSMutableData *mv = [NSMutableData data];
    W32(mv, 0); W32(mv, 0); W32(mv, 0); W32(mv, 1000); W32(mv, (uint32_t)durMs); W32(mv, 0x00010000); W16(mv, 0x0100); WZ(mv, 10);
    uint32_t m[9] = { 0x00010000, 0, 0, 0, 0x00010000, 0, 0, 0, 0x40000000 };
    for (int i = 0; i < 9; i++) W32(mv, m[i]);
    WZ(mv, 24); W32(mv, 3);
    return MkBox("moov", Cat(MkBox("mvhd", mv), BuildTrak(v, 1, YES, durMs), BuildTrak(a, 2, NO, durMs), nil));
}

#pragma mark - plan

static int ChunkCompare(const void *x, const void *y) {
    const TRChunk *a = x, *b = y;
    if (a->start < b->start) return -1;
    if (a->start > b->start) return 1;
    return (int)a->track - (int)b->track;
}

static void MakeChunks(TRMuxTrack *t, int index, NSMutableData *all) {
    const TRSample *sm = [t->samples bytes];
    t->chunkOffsets = [[NSMutableData alloc] init];
    t->chunkCounts = [[NSMutableData alloc] init];
    uint64_t time = 0;
    for (uint64_t i = 0; i < t->nsamples;) {
        uint64_t j = i, dur = 0, bytes = 0;
        while (j < t->nsamples && (j == i || (sm[j].off == sm[j - 1].off + sm[j - 1].size && dur < t->timescale / 2))) {
            dur += sm[j].dur; bytes += sm[j].size; j++;
        }
        TRChunk c; memset(&c, 0, sizeof c);
        c.track = index; c.first = (uint32_t)i; c.count = (uint32_t)(j - i); c.src = sm[i].off; c.size = (uint32_t)bytes;
        c.start = (double)time / t->timescale;
        [all appendBytes:&c length:sizeof c];
        time += dur; i = j;
    }
}

static TRMuxPlan *PlanFromTracks(TRMuxTrack *v, TRMuxTrack *a, NSString *ua, NSString **why) {
    NSMutableData *all = [NSMutableData data];
    MakeChunks(v, 0, all); MakeChunks(a, 1, all);
    NSUInteger n = [all length] / sizeof(TRChunk);
    TRChunk *chunks = malloc(n * sizeof(TRChunk));
    memcpy(chunks, [all bytes], n * sizeof(TRChunk));
    qsort(chunks, n, sizeof(TRChunk), ChunkCompare);
    uint64_t off = 0;
    TRMuxTrack *tr[2] = { v, a };
    // chunk lists in output order (indexes are per track, in the order of the sorted array = their own order)
    for (NSUInteger i = 0; i < n; i++) {
        chunks[i].out = off;
        TRMuxTrack *t = tr[chunks[i].track];
        [t->chunkOffsets appendBytes:&off length:8];
        uint32_t cnt = chunks[i].count; [t->chunkCounts appendBytes:&cnt length:4];
        off += chunks[i].size;
    }
    if (off + 4096ULL > 0xFFFFFFF0ULL) { free(chunks); *why = @"too large"; return nil; }
    uint64_t durMs = (uint64_t)MAX((double)v->duration / v->timescale, (double)a->duration / a->timescale) * 1000;

    NSData *ftyp = MkBox("ftyp", ({ NSMutableData *f = [NSMutableData data]; [f appendBytes:"isom" length:4]; W32(f, 512);
        [f appendBytes:"isomiso2avc1mp41" length:16]; f; }));
    // chunk offsets are relative to the mdat payload; the header size shifts them once it is known
    NSData *moov0 = BuildMoov(v, a, durMs);
    uint64_t base = [ftyp length] + [moov0 length] + 8;
    for (int k = 0; k < 2; k++) {
        uint64_t *co = [tr[k]->chunkOffsets mutableBytes]; NSUInteger nc = [tr[k]->chunkOffsets length] / 8;
        for (NSUInteger i = 0; i < nc; i++) co[i] += base;
    }
    NSData *moov = BuildMoov(v, a, durMs);
    NSMutableData *header = [NSMutableData dataWithData:ftyp];
    [header appendData:moov];
    W32(header, (uint32_t)(off + 8)); [header appendBytes:"mdat" length:4];

    TRMuxPlan *p = [[[TRMuxPlan alloc] init] autorelease];
    p->header = [header retain]; p->chunks = chunks; p->nchunks = n; p->total = [header length] + off;
    p->urls[0] = [v->url retain]; p->urls[1] = [a->url retain]; p->paths[0] = [v->path retain]; p->paths[1] = [a->path retain]; p->ua = [ua copy];
    p->srcEnd[0] = v->srcEnd; p->srcEnd[1] = a->srcEnd;
    return p;
}

static TRMuxPlan *BuildPlan(NSDictionary *video, NSDictionary *audio, NSString *ua, NSString **why) {
    TRMuxTrack *v = LoadTrack(video, ua, why);
    if (!v) { *why = [@"video: " stringByAppendingString:*why ?: @"?"]; return nil; }
    TRMuxTrack *a = LoadTrack(audio, ua, why);
    if (!a) { *why = [@"audio: " stringByAppendingString:*why ?: @"?"]; return nil; }
    return PlanFromTracks(v, a, ua, why);
}

// A track whose fragments were downloaded already (SABR): they are written to one file and read back from it.
static TRMuxTrack *LoadTrackLocal(NSData *initData, NSArray *frags, NSString *path, NSString **why) {
    TRMuxTrack *t = [[[TRMuxTrack alloc] init] autorelease];
    NSData *moov = FindBox(initData, "moov"), *trak = FindBox(moov, "trak"), *mdia = FindBox(trak, "mdia");
    NSData *mdhd = FindBox(mdia, "mdhd"), *minf = FindBox(mdia, "minf"), *stbl = FindBox(minf, "stbl");
    t->tkhd = [FindBox(trak, "tkhd") retain];
    t->hdlr = [FindBox(mdia, "hdlr") retain];
    t->dinf = [FindBox(minf, "dinf") retain];
    t->stsd = [FindBox(stbl, "stsd") retain];
    NSData *vmhd = FindBox(minf, "vmhd"), *smhd = FindBox(minf, "smhd");
    t->mhd = [(vmhd ?: smhd) retain];
    t->mhdType = vmhd ? "vmhd" : "smhd";
    if (!t->tkhd || !t->hdlr || !t->dinf || !t->stsd || !t->mhd || [mdhd length] < 20) { *why = @"unexpected moov"; return nil; }
    const uint8_t *mh = [mdhd bytes];
    t->timescale = mh[0] == 1 ? RD32(mh + 20) : RD32(mh + 12);
    if (!t->timescale) { *why = @"no timescale"; return nil; }
    t->path = [path copy];
    [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) { *why = @"no temp file"; return nil; }
    t->samples = [[NSMutableData alloc] init];
    uint64_t pos = 0;
    for (NSData *f in frags) {
        uint64_t need = 0;
        NSMutableData *out = [NSMutableData data];
        if (!ParseFragment(f, pos, out, &need)) { [fh closeFile]; *why = @"unreadable fragment"; return nil; }
        [t->samples appendData:out];
        [fh writeData:f];
        pos += [f length];
    }
    [fh closeFile];
    t->srcEnd = pos;
    t->allSync = YES; t->minCto = INT32_MAX;
    t->nsamples = [t->samples length] / sizeof(TRSample);
    const TRSample *sm = [t->samples bytes];
    for (uint64_t i = 0; i < t->nsamples; i++) {
        t->duration += sm[i].dur;
        if (sm[i].cto) t->hasCto = YES;
        if (sm[i].cto < 0) t->negCto = YES;
        if (sm[i].cto < t->minCto) t->minCto = sm[i].cto;
        if (!sm[i].sync) t->allSync = NO;
    }
    if (!t->nsamples) { *why = @"no samples"; return nil; }
    return t;
}

#pragma mark - response / server

@interface TRMuxResponse : NSObject <TRHTTPResponse> {
    TRMuxPlan *plan;
    UInt64 offset;
    TRHTTPConnection *connection;
    NSThread *thread;
    NSData *buf[2];
    uint64_t bufStart[2];
    BOOL inflight[2], failed;
    int retries[2];
}
- (id)initWithPlan:(TRMuxPlan *)p connection:(TRHTTPConnection *)c;
@end

@implementation TRMuxResponse
- (id)initWithPlan:(TRMuxPlan *)p connection:(TRHTTPConnection *)c {
    if ((self = [super init])) { plan = [p retain]; connection = c; thread = [[NSThread currentThread] retain]; }
    return self;
}
- (void)dealloc { [plan release]; [thread release]; [buf[0] release]; [buf[1] release]; [super dealloc]; }
- (void)connectionDidClose { @synchronized(self) { connection = nil; } }
- (UInt64)contentLength { return plan->total; }
- (UInt64)offset { return offset; }
- (void)setOffset:(UInt64)o { offset = o; }
- (BOOL)isDone { return failed || offset >= plan->total; }

- (void)wake {
    TRHTTPConnection *c;
    @synchronized(self) { c = connection; }
    if (c) [c performSelector:@selector(responseHasAvailableData) onThread:thread withObject:nil waitUntilDone:NO];
}

- (void)fetchTrack:(int)t from:(uint64_t)src length:(uint64_t)len {
    inflight[t] = YES;
    uint64_t end = MIN(src + len, plan->srcEnd[t]);
    NSString *url = plan->urls[t];
    NSString *ua = plan->ua;
    [self retain];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSInteger code = 0;
        NSData *d = RangeGET(url, ua, src, end - 1, &code);
        @synchronized(self) {
            inflight[t] = NO;
            if ((code == 200 || code == 206) && [d length]) {
                [buf[t] release]; buf[t] = [d retain]; bufStart[t] = src; retries[t] = 0;
            } else if (++retries[t] > 2) {
                NSLog(@"[TubeReplacer] mux: source http %ld at %llu, giving up", (long)code, src);
                failed = YES;
            }
        }
        [self wake];
        [self release];
    });
}

- (NSData *)readDataOfLength:(NSUInteger)length {
    @synchronized(self) {
        if (failed || offset >= plan->total) return nil;
        uint64_t hl = [plan->header length];
        if (offset < hl) {
            NSUInteger n = (NSUInteger)MIN((uint64_t)length, hl - offset);
            NSData *d = [plan->header subdataWithRange:NSMakeRange((NSUInteger)offset, n)];
            offset += n; return d;
        }
        uint64_t mo = offset - hl;
        NSUInteger lo = 0, hi = plan->nchunks;
        while (lo + 1 < hi) { NSUInteger mid = (lo + hi) / 2; if (plan->chunks[mid].out <= mo) lo = mid; else hi = mid; }
        const TRChunk *c = &plan->chunks[lo];
        uint64_t within = mo - c->out, src = c->src + within;
        uint64_t n = MIN((uint64_t)length, (uint64_t)c->size - within);
        int t = c->track;
        if (buf[t] && src >= bufStart[t] && src < bufStart[t] + [buf[t] length]) {
            n = MIN(n, bufStart[t] + [buf[t] length] - src);
            NSData *d = [buf[t] subdataWithRange:NSMakeRange((NSUInteger)(src - bufStart[t]), (NSUInteger)n)];
            offset += n; return d;
        }
        if (plan->paths[t]) {
            // downloaded already: read the window from the file
            NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:plan->paths[t]];
            uint64_t len = MIN(plan->srcEnd[t] - src, MAX((uint64_t)(c->size - within), 2048ULL * 1024));
            [fh seekToFileOffset:src];
            NSData *d = [fh readDataOfLength:(NSUInteger)len];
            [fh closeFile];
            if (![d length]) { failed = YES; return nil; }
            [buf[t] release]; buf[t] = [d retain]; bufStart[t] = src;
            NSUInteger k = (NSUInteger)MIN(n, (uint64_t)[d length]);
            offset += k;
            return [d subdataWithRange:NSMakeRange(0, k)];
        }
        if (!inflight[t]) [self fetchTrack:t from:src length:MAX((uint64_t)(c->size - within), t == 0 ? 1536ULL * 1024 : 256ULL * 1024)];
        return nil;
    }
}
@end

@interface TRMuxJob : NSObject { @public dispatch_semaphore_t done; TRMuxPlan *plan; NSString *why; BOOL finished; } @end
@implementation TRMuxJob
- (id)init { if ((self = [super init])) done = dispatch_semaphore_create(0); return self; }
- (void)dealloc { dispatch_release(done); [plan release]; [why release]; [super dealloc]; }
@end


@interface TRMuxTextResponse : NSObject <TRHTTPResponse> { NSData *data; NSString *mime; UInt64 offset; }
- (id)initWithText:(NSString *)t mime:(NSString *)m;
@end
@implementation TRMuxTextResponse
- (id)initWithText:(NSString *)t mime:(NSString *)m { if ((self = [super init])) { data = [[t dataUsingEncoding:NSUTF8StringEncoding] retain]; mime = [m copy]; } return self; }
- (void)dealloc { [data release]; [mime release]; [super dealloc]; }
- (UInt64)contentLength { return [data length]; }
- (UInt64)offset { return offset; }
- (void)setOffset:(UInt64)o { offset = o; }
- (BOOL)isDone { return offset >= [data length]; }
- (NSDictionary *)httpHeaders { return @{ @"Content-Type": mime ?: @"text/plain", @"Cache-Control": @"no-cache" }; }
- (NSData *)readDataOfLength:(NSUInteger)length {
    if (offset >= [data length]) return nil;
    NSUInteger n = MIN(length, (NSUInteger)([data length] - offset));
    NSData *d = [data subdataWithRange:NSMakeRange((NSUInteger)offset, n)]; offset += n; return d;
}
@end


// A complete reply (status, headers, body) produced by the third-party client emulation (/x/ routes)
@interface TRMuxReplyResponse : NSObject <TRHTTPResponse> { NSData *data; NSDictionary *hdrs; NSInteger code; UInt64 offset; }
- (id)initWithReply:(NSDictionary *)r;
@end
@implementation TRMuxReplyResponse
- (id)initWithReply:(NSDictionary *)r {
    if ((self = [super init])) {
        data = [([r[@"body"] isKindOfClass:[NSData class]] ? r[@"body"] : [NSData data]) retain];
        code = [r[@"status"] integerValue] ?: 200;
        NSMutableDictionary *h = [NSMutableDictionary dictionaryWithObject:r[@"type"] ?: @"text/plain" forKey:@"Content-Type"];
        if ([r[@"location"] length]) h[@"Location"] = r[@"location"];
        h[@"Cache-Control"] = @"no-cache";
        hdrs = [h retain];
    }
    return self;
}
- (void)dealloc { [data release]; [hdrs release]; [super dealloc]; }
- (NSInteger)status { return code; }
- (UInt64)contentLength { return [data length]; }
- (UInt64)offset { return offset; }
- (void)setOffset:(UInt64)o { offset = o; }
- (BOOL)isDone { return offset >= [data length]; }
- (NSDictionary *)httpHeaders { return hdrs; }
- (NSData *)readDataOfLength:(NSUInteger)length {
    if (offset >= [data length]) return nil;
    NSUInteger n = MIN(length, (NSUInteger)([data length] - offset));
    NSData *d = [data subdataWithRange:NSMakeRange((NSUInteger)offset, n)]; offset += n; return d;
}
@end

static NSDictionary *(^gProxyHandler)(NSString *method, NSString *url, NSDictionary *headers, NSData *body) = nil;

#pragma mark - chunking proxy (plain progressive streams)

// One proxied stream: the app asks 127.0.0.1 for ranges; each is fetched from YouTube in small ranged requests, and
// when YouTube answers 403 / an error the stream URL is refreshed (refresh block) and the same range retried.
@interface TRProxySrc : NSObject {
@public
    NSString *url, *ua, *label;
    uint64_t total, served;
    NSString *(^refresh)(void);
    int refreshes;
}
@end
@implementation TRProxySrc
- (void)dealloc { [url release]; [ua release]; [label release]; [refresh release]; [super dealloc]; }
@end

extern void (*TRMuxLogHook)(NSString *line);
#define TR_PROXY_CHUNK (1536ULL * 1024)

@interface TRProxyResponse : NSObject <TRHTTPResponse> {
    TRProxySrc *src;
    UInt64 offset;
    TRHTTPConnection *connection;
    NSThread *thread;
    NSData *buf, *nxt;
    uint64_t bufStart, nxtStart, inflightStart;
    BOOL inflight, failed;
    int retries;
}
- (id)initWithSrc:(TRProxySrc *)s connection:(TRHTTPConnection *)c;
@end

@implementation TRProxyResponse
- (id)initWithSrc:(TRProxySrc *)s connection:(TRHTTPConnection *)c {
    if ((self = [super init])) { src = [s retain]; connection = c; thread = [[NSThread currentThread] retain]; }
    return self;
}
- (void)dealloc { [src release]; [thread release]; [buf release]; [nxt release]; [super dealloc]; }
- (void)connectionDidClose { if (TRMuxLogHook) TRMuxLogHook([NSString stringWithFormat:@"stream closed %@ at %llu of %llu", src->label, (unsigned long long)offset, (unsigned long long)src->total]); @synchronized(self) { connection = nil; } }
- (UInt64)contentLength { return src->total; }
- (UInt64)offset { return offset; }
- (void)setOffset:(UInt64)o { offset = o; }
- (BOOL)isDone { return failed || offset >= src->total; }
- (NSDictionary *)httpHeaders { return @{ @"Content-Type": @"video/mp4", @"Accept-Ranges": @"bytes" }; }

- (void)wake {
    TRHTTPConnection *c;
    @synchronized(self) { c = connection; }
    if (c) [c performSelector:@selector(responseHasAvailableData) onThread:thread withObject:nil waitUntilDone:NO];
}

- (void)fetchFrom:(uint64_t)from {
    inflight = YES; inflightStart = from;
    uint64_t end = MIN(from + TR_PROXY_CHUNK, src->total) - 1;
    [self retain];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSInteger code = 0;
        NSData *d = nil;
        for (int attempt = 0; attempt < 3; attempt++) {
            NSString *url, *ua;
            @synchronized(src) { url = [[src->url retain] autorelease]; ua = [[src->ua retain] autorelease]; }
            d = RangeGET(url, ua, from, end, &code);
            if ((code == 200 || code == 206) && [d length]) break;
            NSLog(@"[TubeReplacer] proxy: %@ http %ld at byte %llu (%llu served so far), attempt %d", src->label, (long)code, from, src->served, attempt + 1);
            if (src->refresh && attempt < 2) {
                NSString *nu = src->refresh();
                if ([nu length]) { @synchronized(src) { [src->url release]; src->url = [nu copy]; src->refreshes++; } NSLog(@"[TubeReplacer] proxy: %@ got a fresh stream URL", src->label); }
                else NSLog(@"[TubeReplacer] proxy: %@ could not refresh the stream URL", src->label);
            } else [NSThread sleepForTimeInterval:0.5];
        }
        if (TRMuxLogHook && (from == 0 || code != 206 || ![d length])) TRMuxLogHook([NSString stringWithFormat:@"stream chunk %@ from %llu -> http %ld, %lu bytes", src->label, (unsigned long long)from, (long)code, (unsigned long)[d length]]);
        @synchronized(self) {
            inflight = NO;
            if ((code == 200 || code == 206) && [d length]) {
                if (code == 200 && from > 0) { failed = YES; }   // the server ignored the range
                else {
                    retries = 0;
                    @synchronized(src) { src->served += [d length]; }
                    if (buf && from == bufStart + [buf length]) { [nxt release]; nxt = [d retain]; nxtStart = from; }
                    else { [buf release]; buf = [d retain]; bufStart = from; }
                }
            } else if (++retries > 1) {
                NSLog(@"[TubeReplacer] proxy: %@ giving up at byte %llu (http %ld)", src->label, from, (long)code);
                failed = YES;
            }
        }
        [self wake];
        [self release];
    });
}

- (NSData *)readDataOfLength:(NSUInteger)length {
    @synchronized(self) {
        if (failed || offset >= src->total) return nil;
        for (int pass = 0; pass < 2; pass++) {
            if (buf && offset >= bufStart && offset < bufStart + [buf length]) {
                uint64_t end = bufStart + [buf length];
                NSUInteger n = (NSUInteger)MIN((uint64_t)length, end - offset);
                NSData *d = [buf subdataWithRange:NSMakeRange((NSUInteger)(offset - bufStart), n)];
                offset += n;
                if (end - offset < 512 * 1024 && end < src->total && !inflight && !nxt) [self fetchFrom:end];
                return d;
            }
            if (nxt && offset >= nxtStart && offset < nxtStart + [nxt length]) {
                [buf release]; buf = nxt; bufStart = nxtStart; nxt = nil;
                continue;
            }
            break;
        }
        if (!inflight) { [nxt release]; nxt = nil; [self fetchFrom:offset]; }
        return nil;
    }
}
@end

// total length from Content-Range of a 1-byte probe
static uint64_t TRLengthFromRange(NSString *cr) {
    NSRange r = [cr rangeOfString:@"/" options:NSBackwardsSearch];
    if (r.location != NSNotFound) return strtoull([[cr substringFromIndex:r.location + 1] UTF8String], NULL, 10);
    return 0;
}
static uint64_t ProbeLength(NSString *url, NSString *ua) {
#ifdef TR_HAVE_TLS
    NSURL *u = [NSURL URLWithString:url];
    if (TRTLSAvailable() && [[[u scheme] lowercaseString] isEqualToString:@"https"]) {
        NSMutableDictionary *h = [NSMutableDictionary dictionaryWithObject:@"bytes=0-0" forKey:@"Range"];
        if ([ua length]) h[@"User-Agent"] = ua;
        NSInteger code = 0; NSDictionary *rh = nil; NSString *err = nil;
        NSData *d = TRTLSRequest(@"GET", u, h, nil, 15.0, &code, &rh, &err);
        if (d && code == 200) { uint64_t n = (uint64_t)[rh[@"content-length"] longLongValue]; if (n) return n; }
        if (d) { uint64_t n = TRLengthFromRange(rh[@"content-range"]); if (n) return n; }
    }
#endif
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:15.0];
    if ([ua length]) [req setValue:ua forHTTPHeaderField:@"User-Agent"];
    [req setValue:@"bytes=0-0" forHTTPHeaderField:@"Range"];
    NSHTTPURLResponse *resp = nil;
    [NSURLConnection sendSynchronousRequest:req returningResponse:&resp error:nil];
    if (![resp isKindOfClass:[NSHTTPURLResponse class]]) return 0;
    return TRLengthFromRange([[resp allHeaderFields] objectForKey:@"Content-Range"]);
}

void (*TRMuxLogHook)(NSString *line) = NULL;
static NSDictionary *(^gStreamResolver)(NSString *vid) = nil;

#pragma mark - HLS remux (TubeX's way): fMP4 fragments -> MPEG-TS segments on demand

// One adaptive stream (video or audio) of a remux set: its init data and fragment table (from sidx only, so the
// playlists exist after two small range requests; each fragment is fetched and converted when the player asks for it).
@interface TRHLSTrack : NSObject {
@public
    NSString *url, *ua;
    BOOL video;
    uint32_t timescale;      // mdhd
    uint32_t sidxTimescale;
    uint64_t ept;            // sidx earliest presentation time
    NSUInteger nfrags;
    uint64_t *fragOff;       // absolute byte offsets
    uint32_t *fragSize;
    uint64_t *fragStart;     // start time in sidx timescale
    uint32_t *fragDur;
    // video
    NSData *sps, *pps; int nalLen;
    // audio
    int aacObj, aacFreqIdx, aacChannels;
    int width, height, bitrate;
    NSString *codecs;
}
@end
@implementation TRHLSTrack
- (void)dealloc { [url release]; [ua release]; [sps release]; [pps release]; [codecs release]; free(fragOff); free(fragSize); free(fragStart); free(fragDur); [super dealloc]; }
@end

@interface TRHLSSet : NSObject { @public NSMutableArray *videos; TRHLSTrack *audio; NSCache *segCache; }
@end
@implementation TRHLSSet
- (void)dealloc { [videos release]; [audio release]; [segCache release]; [super dealloc]; }
@end

static NSMutableDictionary *gHLSSets = nil;

static const uint8_t *TRFindBytes(const uint8_t *p, size_t n, const char *tag) {
    for (size_t i = 0; i + 4 <= n; i++) if (!memcmp(p + i, tag, 4)) return p + i;
    return NULL;
}

static TRHLSTrack *TRHLSLoadTrack(NSDictionary *fmt, NSString *ua, BOOL video, NSString **why) {
    NSString *url = fmt[@"url"];
    NSDictionary *ir = fmt[@"initRange"], *xr = fmt[@"indexRange"];
    if (![url length] || ![ir isKindOfClass:[NSDictionary class]] || ![xr isKindOfClass:[NSDictionary class]]) { *why = @"no ranges"; return nil; }
    uint64_t is = [ir[@"start"] longLongValue], ie = [ir[@"end"] longLongValue], xs = [xr[@"start"] longLongValue], xe = [xr[@"end"] longLongValue];
    NSInteger code = 0;
    NSData *head = nil;
    for (int a = 0; a < 3 && ![head length]; a++) { head = RangeGET(url, ua, is, xe, &code); if (code != 200 && code != 206) head = nil; }
    if ([head length] < xe - is + 1) { *why = [NSString stringWithFormat:@"init http %ld", (long)code]; return nil; }
    NSData *initData = [head subdataWithRange:NSMakeRange(0, (NSUInteger)(ie - is + 1))];
    NSData *sidxData = [head subdataWithRange:NSMakeRange((NSUInteger)(xs - is), (NSUInteger)(xe - xs + 1))];
    TRHLSTrack *t = [[[TRHLSTrack alloc] init] autorelease];
    t->url = [url copy]; t->ua = [ua copy]; t->video = video;
    NSData *moov = FindBox(initData, "moov"), *trak = FindBox(moov, "trak"), *mdia = FindBox(trak, "mdia");
    NSData *mdhd = FindBox(mdia, "mdhd"), *stbl = FindBox(FindBox(mdia, "minf"), "stbl"), *stsd = FindBox(stbl, "stsd");
    if ([mdhd length] < 20 || ![stsd length]) { *why = @"unexpected moov"; return nil; }
    const uint8_t *mh = [mdhd bytes];
    t->timescale = mh[0] == 1 ? RD32(mh + 20) : RD32(mh + 12);
    const uint8_t *sd = [stsd bytes]; size_t sn = [stsd length];
    if (video) {
        const uint8_t *c = TRFindBytes(sd, sn, "avcC");
        if (!c || c + 10 > sd + sn) { *why = @"no avcC (not H.264)"; return nil; }
        const uint8_t *q = c + 4;
        t->nalLen = (q[4] & 3) + 1;
        int nsps = q[5] & 0x1F; const uint8_t *r = q + 6;
        if (nsps < 1 || r + 2 > sd + sn) { *why = @"no SPS"; return nil; }
        uint16_t l = (r[0] << 8) | r[1]; t->sps = [[NSData dataWithBytes:r + 2 length:l] retain]; r += 2 + l;
        for (int i = 1; i < nsps; i++) { uint16_t l2 = (r[0] << 8) | r[1]; r += 2 + l2; }
        int npps = r[0]; r++;
        if (npps < 1) { *why = @"no PPS"; return nil; }
        uint16_t pl = (r[0] << 8) | r[1]; t->pps = [[NSData dataWithBytes:r + 2 length:pl] retain];
        t->codecs = [[NSString stringWithFormat:@"avc1.%02x%02x%02x", q[1], q[2], q[3]] copy];
    } else {
        const uint8_t *e = TRFindBytes(sd, sn, "esds");
        if (!e) { *why = @"no esds (not AAC)"; return nil; }
        const uint8_t *end = sd + sn, *x = e + 4 + 4; // after "esds" + version/flags
        const uint8_t *asc = NULL;
        while (x + 2 < end) { if (x[0] == 0x05) { x++; while (x < end && (*x & 0x80)) x++; x++; asc = x; break; } x++; }
        if (!asc || asc + 2 > end) { *why = @"no AudioSpecificConfig"; return nil; }
        t->aacObj = asc[0] >> 3; t->aacFreqIdx = ((asc[0] & 7) << 1) | (asc[1] >> 7); t->aacChannels = (asc[1] >> 3) & 0xF;
        if (t->aacObj < 1 || t->aacObj > 4) t->aacObj = 2;
        t->codecs = [[NSString stringWithFormat:@"mp4a.40.%d", t->aacObj] copy];
    }
    NSData *sidx = FindBox(sidxData, "sidx");
    if ([sidx length] < 24) { *why = @"no sidx"; return nil; }
    const uint8_t *sp = [sidx bytes];
    t->sidxTimescale = RD32(sp + 8);
    size_t o = 12; uint64_t firstOffset;
    if (sp[0] == 0) { t->ept = RD32(sp + o); firstOffset = RD32(sp + o + 4); o += 8; } else { t->ept = RD64(sp + o); firstOffset = RD64(sp + o + 8); o += 16; }
    o += 2;
    uint32_t refs = ((uint32_t)sp[o] << 8) | sp[o + 1]; o += 2;
    if (!refs || o + (size_t)refs * 12 > [sidx length] || !t->sidxTimescale) { *why = @"bad sidx"; return nil; }
    t->nfrags = refs;
    t->fragOff = calloc(refs, sizeof(uint64_t)); t->fragSize = calloc(refs, sizeof(uint32_t));
    t->fragStart = calloc(refs, sizeof(uint64_t)); t->fragDur = calloc(refs, sizeof(uint32_t));
    uint64_t pos = xe + 1 + firstOffset, tm = t->ept;
    for (uint32_t i = 0; i < refs; i++) {
        t->fragOff[i] = pos; t->fragSize[i] = RD32(sp + o) & 0x7FFFFFFF; t->fragDur[i] = RD32(sp + o + 4); t->fragStart[i] = tm;
        pos += t->fragSize[i]; tm += t->fragDur[i]; o += 12;
    }
    t->width = [fmt[@"width"] intValue]; t->height = [fmt[@"height"] intValue]; t->bitrate = [fmt[@"bitrate"] intValue];
    return t;
}

// ---- MPEG-TS writer ----
static uint32_t TRCRC32(const uint8_t *d, size_t n) {
    uint32_t c = 0xFFFFFFFF;
    for (size_t i = 0; i < n; i++) { c ^= (uint32_t)d[i] << 24; for (int k = 0; k < 8; k++) c = (c & 0x80000000) ? (c << 1) ^ 0x04C11DB7 : c << 1; }
    return c;
}
static void TRTSPsi(NSMutableData *out, uint16_t pid, const uint8_t *sec, size_t len, uint8_t *cc) {
    uint8_t pkt[188]; memset(pkt, 0xFF, 188);
    pkt[0] = 0x47; pkt[1] = 0x40 | (pid >> 8); pkt[2] = pid; pkt[3] = 0x10 | ((*cc)++ & 0xF);
    pkt[4] = 0; memcpy(pkt + 5, sec, len);
    [out appendBytes:pkt length:188];
}
// PAT + PMT: H.264 on 0x100 (carries the PCR), AAC (ADTS) on 0x101
static void TRTSTables(NSMutableData *out, uint8_t *ccPat, uint8_t *ccPmt) {
    uint8_t pat[16] = { 0x00, 0xB0, 0x0D, 0x00, 0x01, 0xC1, 0x00, 0x00, 0x00, 0x01, 0xF0, 0x00 };
    uint32_t c = TRCRC32(pat, 12); pat[12] = c >> 24; pat[13] = c >> 16; pat[14] = c >> 8; pat[15] = c;
    TRTSPsi(out, 0, pat, 16, ccPat);
    uint8_t pmt[26] = { 0x02, 0xB0, 0x17, 0x00, 0x01, 0xC1, 0x00, 0x00, 0xE1, 0x00, 0xF0, 0x00,
                        0x1B, 0xE1, 0x00, 0xF0, 0x00,
                        0x0F, 0xE1, 0x01, 0xF0, 0x00 };
    c = TRCRC32(pmt, 22); pmt[22] = c >> 24; pmt[23] = c >> 16; pmt[24] = c >> 8; pmt[25] = c;
    TRTSPsi(out, 0x1000, pmt, 26, ccPmt);
}
static void TRPutTS(uint8_t *p, uint8_t marker, uint64_t t) {
    p[0] = marker | (((t >> 30) & 7) << 1) | 1; p[1] = t >> 22; p[2] = ((t >> 14) & 0xFF) | 1; p[3] = t >> 7; p[4] = ((t << 1) & 0xFF) | 1;
}
// one PES packet split into TS packets
static void TRTSPes(NSMutableData *out, uint16_t pid, uint8_t sid, uint64_t pts, uint64_t dts, BOOL withDts, BOOL pcr, BOOL rap, NSData *es, uint8_t *cc) {
    uint8_t hdr[19]; size_t hl = 0;
    hdr[0] = 0; hdr[1] = 0; hdr[2] = 1; hdr[3] = sid;
    size_t optLen = withDts ? 10 : 5;
    size_t pesLen = 3 + optLen + [es length];
    if (sid == 0xE0 || pesLen > 0xFFFF) pesLen = 0; // video: unbounded
    hdr[4] = pesLen >> 8; hdr[5] = pesLen; hdr[6] = 0x80; hdr[7] = withDts ? 0xC0 : 0x80; hdr[8] = optLen;
    TRPutTS(hdr + 9, withDts ? 0x30 : 0x20, pts);
    if (withDts) TRPutTS(hdr + 14, 0x10, dts);
    hl = 9 + optLen;
    NSMutableData *pes = [NSMutableData dataWithBytes:hdr length:hl]; [pes appendData:es];
    const uint8_t *p = [pes bytes]; size_t n = [pes length], pos = 0; BOOL first = YES;
    while (pos < n) {
        uint8_t pkt[188]; size_t h = 4;
        pkt[0] = 0x47; pkt[1] = (first ? 0x40 : 0) | (pid >> 8); pkt[2] = pid;
        size_t left = n - pos;
        BOOL adapt = NO; size_t afLen = 0; uint8_t af[188]; size_t afUsed = 0;
        if (first && (pcr || rap)) {
            adapt = YES;
            af[1] = (rap ? 0x40 : 0) | (pcr ? 0x10 : 0); afUsed = 2;
            if (pcr) { uint64_t b = dts; af[2] = b >> 25; af[3] = b >> 17; af[4] = b >> 9; af[5] = b >> 1; af[6] = ((b & 1) << 7) | 0x7E; af[7] = 0; afUsed = 8; }
        }
        size_t room = 184 - (adapt ? afUsed : 0);
        if (left < room) {
            // stuff with the adaptation field (need = its bytes incl. the length byte)
            size_t need = 184 - left;
            if (!adapt) { adapt = YES; if (need == 1) afUsed = 1; else { af[1] = 0; afUsed = 2; } }
            for (size_t i = afUsed; i < need; i++) af[i] = 0xFF;
            if (need > afUsed) afUsed = need;
        }
        if (adapt) { afLen = afUsed; af[0] = afLen - 1; }
        pkt[3] = (adapt ? 0x30 : 0x10) | ((*cc)++ & 0xF);
        if (adapt) { memcpy(pkt + h, af, afLen); h += afLen; }
        size_t take = MIN(188 - h, left);
        memcpy(pkt + h, p + pos, take); pos += take;
        if (h + take < 188) memset(pkt + h + take, 0xFF, 188 - h - take);
        [out appendBytes:pkt length:188];
        first = NO;
    }
}

// a parsed fragment: its bytes and sample table (audio fragments are shared by neighbouring video segments)
@interface TRHLSFrag : NSObject { @public NSData *data, *samples; uint64_t off; } @end
@implementation TRHLSFrag
- (void)dealloc { [data release]; [samples release]; [super dealloc]; }
@end
// a byte span of a stream in small pieces over a few connections at once (as YouTube's own player asks for it):
// googlevideo slows down each connection, so one big request for a HD fragment can take longer than its time limit
static NSData *TRPiecesGET(NSString *url, NSString *ua, uint64_t start, uint32_t size, NSInteger *codeOut) {
    const uint32_t piece = 256 * 1024;
    NSUInteger n = (size + piece - 1) / piece;
    if (n <= 1) {
        NSData *d = nil; NSInteger code = 0;
        for (int a = 0; a < 3 && !d; a++) { d = RangeGET(url, ua, start, start + size - 1, &code); if ((code != 200 && code != 206) || [d length] < size) d = nil; }
        if (codeOut) *codeOut = code;
        return d;
    }
    static dispatch_semaphore_t slots = NULL;   // at most 6 downloads at once over all pieces (prefetch included)
    static dispatch_once_t so; dispatch_once(&so, ^{ slots = dispatch_semaphore_create(6); });
    NSMutableData *buf = [NSMutableData dataWithLength:size]; // used inside the blocks, which keep it alive past a time-out
    __block BOOL bad = NO; __block NSInteger lastCode = 0;
    dispatch_group_t g = dispatch_group_create();
    for (NSUInteger i = 0; i < n; i++) {
        dispatch_group_async(g, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            if (bad) return;
            uint64_t s0 = start + (uint64_t)i * piece; uint32_t len = (uint32_t)MIN((uint64_t)piece, start + size - s0);
            dispatch_semaphore_wait(slots, DISPATCH_TIME_FOREVER);
            NSData *d = nil; NSInteger code = 0;
            for (int a = 0; a < 4 && !d && !bad; a++) { @autoreleasepool { d = [RangeGET(url, ua, s0, s0 + len - 1, &code) retain]; } if ((code != 200 && code != 206) || [d length] < len) { [d release]; d = nil; } }
            dispatch_semaphore_signal(slots);
            if (d) { memcpy((uint8_t *)[buf mutableBytes] + (s0 - start), [d bytes], len); [d release]; } else { bad = YES; lastCode = code; }
        });
    }
    long timedOut = dispatch_group_wait(g, dispatch_time(DISPATCH_TIME_NOW, 90 * NSEC_PER_SEC));
    dispatch_release(g);
    if (codeOut) *codeOut = lastCode ?: 206;
    if (timedOut) { bad = YES; return nil; }
    return bad ? nil : buf;
}
static TRHLSFrag *TRHLSFetchFrag(TRHLSTrack *t, NSUInteger k, NSCache *cache, NSString **why) {
    NSString *key = [NSString stringWithFormat:@"%p/%lu", t, (unsigned long)k];
    TRHLSFrag *f = [cache objectForKey:key];
    if (f) return f;
    uint64_t fo = t->fragOff[k]; uint32_t fs = t->fragSize[k];
    NSInteger code = 0;
    NSTimeInterval t0 = [NSDate timeIntervalSinceReferenceDate];
    NSData *frag = TRPiecesGET(t->url, t->ua, fo, fs, &code);
    if (!frag) { *why = [NSString stringWithFormat:@"fragment http %ld", (long)code]; return nil; }
    if (t->video && (k < 3 || k % 20 == 0) && TRMuxLogHook)
        TRMuxLogHook([NSString stringWithFormat:@"piece %lu (%ldp): %u KB in %.1fs", (unsigned long)k, (long)t->height, fs / 1024, [NSDate timeIntervalSinceReferenceDate] - t0]);
    NSMutableData *samples = [NSMutableData data]; uint64_t need = 0;
    if (!ParseFragment(frag, fo, samples, &need)) { *why = @"unreadable fragment"; return nil; }
    f = [[[TRHLSFrag alloc] init] autorelease];
    f->data = [frag retain]; f->samples = [samples retain]; f->off = fo;
    [cache setObject:f forKey:key cost:[frag length]];
    return f;
}

typedef struct { uint64_t dts, pts; BOOL video, sync; NSUInteger frag; NSUInteger idx; } TRHLSUnit;
static int TRHLSUnitCmp(const void *x, const void *y) {
    const TRHLSUnit *a = x, *b = y;
    if (a->dts != b->dts) return a->dts < b->dts ? -1 : 1;
    return a->video == b->video ? 0 : (a->video ? -1 : 1);
}

// video fragment k of rendition t, with the audio samples of the same time span: one ordinary muxed MPEG-TS segment
static NSData *TRHLSSegment(TRHLSTrack *t, TRHLSTrack *au, NSUInteger k, NSCache *cache, NSString **why) {
    if (k >= t->nfrags) { *why = @"no such fragment"; return nil; }
    TRHLSFrag *vf = TRHLSFetchFrag(t, k, cache, why);
    if (!vf) return nil;
    double segStart = (double)t->fragStart[k] / t->sidxTimescale, segEnd = segStart + (double)t->fragDur[k] / t->sidxTimescale;
    if (k + 1 == t->nfrags) segEnd += 3600; // the last segment takes the rest of the audio
    if (k == 0) segStart = -3600;
    NSMutableArray *afrags = [NSMutableArray array];
    NSMutableData *units = [NSMutableData data];
    const TRSample *vs = [vf->samples bytes]; NSUInteger nv = [vf->samples length] / sizeof(TRSample);
    uint64_t vbase = (uint64_t)llround((double)t->fragStart[k] / t->sidxTimescale * 90000.0) + 90000, tacc = 0;
    for (NSUInteger i = 0; i < nv; i++) {
        TRHLSUnit u = { 0 };
        u.dts = vbase + tacc * 90000 / t->timescale;
        u.pts = vbase + (uint64_t)((int64_t)tacc + vs[i].cto) * 90000 / t->timescale;
        u.video = YES; u.sync = vs[i].sync; u.idx = i;
        tacc += vs[i].dur;
        [units appendBytes:&u length:sizeof u];
    }
    // audio fragments overlapping [segStart, segEnd)
    for (NSUInteger j = 0; j < au->nfrags; j++) {
        double as = (double)au->fragStart[j] / au->sidxTimescale, ae = as + (double)au->fragDur[j] / au->sidxTimescale;
        if (ae <= segStart || as >= segEnd) continue;
        TRHLSFrag *af = TRHLSFetchFrag(au, j, cache, why);
        if (!af) return nil;
        NSUInteger fi = [afrags count]; [afrags addObject:af];
        const TRSample *as_ = [af->samples bytes]; NSUInteger na = [af->samples length] / sizeof(TRSample);
        uint64_t abase = (uint64_t)llround(as * 90000.0) + 90000, aacc = 0;
        for (NSUInteger i = 0; i < na; i++) {
            double st = as + (double)aacc / au->timescale;
            uint64_t d = abase + aacc * 90000 / au->timescale;
            aacc += as_[i].dur;
            if (st < segStart || st >= segEnd) continue;
            TRHLSUnit u = { 0 };
            u.dts = d; u.pts = d; u.video = NO; u.frag = fi; u.idx = i;
            [units appendBytes:&u length:sizeof u];
        }
    }
    NSUInteger nu = [units length] / sizeof(TRHLSUnit);
    qsort([units mutableBytes], nu, sizeof(TRHLSUnit), TRHLSUnitCmp);
    const TRHLSUnit *us = [units bytes];
    NSMutableData *out = [NSMutableData dataWithCapacity:[vf->data length] + [vf->data length] / 4];
    uint8_t ccPat = 0, ccPmt = 0, ccV = 0, ccA = 0;
    TRTSTables(out, &ccPat, &ccPmt);
    static const uint8_t aud[6] = { 0, 0, 0, 1, 0x09, 0xF0 }, sc[4] = { 0, 0, 0, 1 };
    const uint8_t *vb = [vf->data bytes];
    BOOL firstV = YES;
    for (NSUInteger x = 0; x < nu; x++) {
        const TRHLSUnit *u = &us[x];
        if (u->video) {
            const TRSample *sm = &vs[u->idx];
            uint64_t so = sm->off - vf->off;
            if (so + sm->size > [vf->data length]) { *why = @"sample outside the fragment"; return nil; }
            NSMutableData *es = [NSMutableData dataWithCapacity:sm->size + 64];
            [es appendBytes:aud length:6];
            if (sm->sync) { [es appendBytes:sc length:4]; [es appendData:t->sps]; [es appendBytes:sc length:4]; [es appendData:t->pps]; }
            const uint8_t *p = vb + so; uint32_t left = sm->size;
            while (left > (uint32_t)t->nalLen) {
                uint32_t l = 0; for (int b = 0; b < t->nalLen; b++) l = (l << 8) | p[b];
                p += t->nalLen; left -= t->nalLen;
                if (l > left) break;
                [es appendBytes:sc length:4]; [es appendBytes:p length:l];
                p += l; left -= l;
            }
            TRTSPes(out, 0x100, 0xE0, u->pts, u->dts, YES, YES, sm->sync || firstV, es, &ccV);
            firstV = NO;
        } else {
            TRHLSFrag *af = afrags[u->frag];
            const TRSample *sm = &((const TRSample *)[af->samples bytes])[u->idx];
            uint64_t so = sm->off - af->off;
            if (so + sm->size > [af->data length]) continue;
            uint32_t fl = sm->size + 7;
            uint8_t h[7] = { 0xFF, 0xF1, (uint8_t)(((au->aacObj - 1) << 6) | (au->aacFreqIdx << 2) | (au->aacChannels >> 2)),
                             (uint8_t)(((au->aacChannels & 3) << 6) | (fl >> 11)), (uint8_t)(fl >> 3), (uint8_t)(((fl & 7) << 5) | 0x1F), 0xFC };
            NSMutableData *es = [NSMutableData dataWithBytes:h length:7]; [es appendBytes:(const uint8_t *)[af->data bytes] + so length:sm->size];
            TRTSPes(out, 0x101, 0xC0, u->pts, u->pts, NO, NO, NO, es, &ccA);
        }
    }
    return out;
}

static NSString *TRHLSMediaPlaylist(TRHLSTrack *t, NSString *prefix) {
    double maxd = 1;
    for (NSUInteger i = 0; i < t->nfrags; i++) maxd = MAX(maxd, (double)t->fragDur[i] / t->sidxTimescale);
    NSMutableString *m = [NSMutableString stringWithFormat:@"#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:%ld\n#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n", (long)ceil(maxd)];
    for (NSUInteger i = 0; i < t->nfrags; i++) [m appendFormat:@"#EXTINF:%.3f,\n%@%lu.ts\n", (double)t->fragDur[i] / t->sidxTimescale, prefix, (unsigned long)i];
    [m appendString:@"#EXT-X-ENDLIST\n"];
    return m;
}

static NSObject<TRHTTPResponse> *TRHLSResponse(NSString *path) {
    // /h/<set>/<file>
    NSArray *parts = [path componentsSeparatedByString:@"/"];
    if ([parts count] < 4) return nil;
    NSString *sname = parts[2], *file = [[parts[3] componentsSeparatedByString:@"?"] objectAtIndex:0];
    TRHLSSet *set = nil;
    @synchronized ([TRHLSSet class]) { set = [[gHLSSets[sname] retain] autorelease]; }
    if (!set) return nil;
    if ([file isEqualToString:@"master.m3u8"]) {
        // the audio rides in every video segment (the apps' own HLS proxies know plain muxed variants only)
        NSMutableString *m = [NSMutableString stringWithString:@"#EXTM3U\n#EXT-X-VERSION:3\n"];
        for (NSUInteger i = 0; i < [set->videos count]; i++) {
            TRHLSTrack *v = set->videos[i];
            [m appendFormat:@"#EXT-X-STREAM-INF:PROGRAM-ID=1,BANDWIDTH=%ld,RESOLUTION=%ldx%ld,CODECS=\"%@,%@\"\nv%lu.m3u8\n",
                (long)(v->bitrate + set->audio->bitrate ?: 2000000), (long)v->width, (long)v->height, v->codecs, set->audio->codecs, (unsigned long)i];
        }
        return [[[TRMuxTextResponse alloc] initWithText:m mime:@"application/vnd.apple.mpegurl"] autorelease];
    }
    if ([file hasPrefix:@"v"] && [file hasSuffix:@".m3u8"]) {
        NSUInteger vi = (NSUInteger)[[file substringWithRange:NSMakeRange(1, [file length] - 6)] integerValue];
        if (vi >= [set->videos count]) return nil;
        { TRHLSTrack *pv = set->videos[vi]; NSLog(@"[TubeReplacer] remux: the player asked for %@ = %ldx%ld (%@)", file, (long)pv->width, (long)pv->height, pv->codecs); }
        return [[[TRMuxTextResponse alloc] initWithText:TRHLSMediaPlaylist(set->videos[vi], [NSString stringWithFormat:@"v%lu_", (unsigned long)vi]) mime:@"application/vnd.apple.mpegurl"] autorelease];
    }
    if ([file hasSuffix:@".ts"] && [file hasPrefix:@"v"]) {
        NSArray *vk = [[file substringWithRange:NSMakeRange(1, [file length] - 4)] componentsSeparatedByString:@"_"];
        if ([vk count] != 2) return nil;
        NSUInteger vi = (NSUInteger)[vk[0] integerValue], k = (NSUInteger)[vk[1] integerValue];
        if (vi >= [set->videos count]) return nil;
        TRHLSTrack *t = set->videos[vi];
        NSString *why = nil;
        NSTimeInterval t0 = [NSDate timeIntervalSinceReferenceDate];
        NSData *seg = TRHLSSegment(t, set->audio, k, set->segCache, &why);
        if (!seg) { NSLog(@"[TubeReplacer] remux: %@ failed: %@", file, why); if (TRMuxLogHook) TRMuxLogHook([NSString stringWithFormat:@"local stream %@ failed: %@", file, why]); return nil; }
        if (k < 3 || k % 20 == 0) NSLog(@"[TubeReplacer] remux: %@ %lu bytes in %.2fs", file, (unsigned long)[seg length], [NSDate timeIntervalSinceReferenceDate] - t0);
        // fetch the next fragments while this one plays
        if (k + 1 < t->nfrags) {
            TRHLSTrack *tt = [t retain]; TRHLSSet *ss = [set retain];
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
                NSString *w = nil;
                for (NSUInteger n = k + 1; n < tt->nfrags && n <= k + 3; n++) { @autoreleasepool { TRHLSFetchFrag(tt, n, ss->segCache, &w); } }
                [tt release]; [ss release];
            });
        }
        return [[[TRMuxReplyResponse alloc] initWithReply:@{ @"status": @200, @"type": @"video/MP2T", @"body": seg }] autorelease];
    }
    return nil;
}

#pragma mark - HD for the stable routes (third-party clients): TubeX's visionOS streams as a local HLS stream

static int gTRRouteQuality = 360;
void TRSetRouteQuality(int h) { gTRRouteQuality = h > 0 ? h : 360; }
// the devices the local stream's players speak as (like playerservice's TubeX ones): picked again with each new visitor id
static const struct { NSString *model, *version, *uaVersion; } kMXIOS[] = {
    { @"iPhone16,2", @"18.3.2.22D82", @"18_3_2" }, { @"iPhone16,1", @"18.1.1.22B91", @"18_1_1" }, { @"iPhone15,3", @"17.6.1.21G93", @"17_6_1" },
    { @"iPhone17,1", @"18.2.1.22C161", @"18_2_1" }, { @"iPhone15,2", @"18.0.22A3354", @"18_0" }, { @"iPhone14,5", @"17.5.1.21F90", @"17_5_1" },
};
static NSString *const kMXTizen[] = { @"6.0", @"5.5", @"6.5" };
static const struct { NSString *os, *safari; } kMXVision[] = { { @"1.0.21N305", @"17.4" }, { @"1.1.21O211", @"17.4" }, { @"1.2.21O589", @"17.5" }, { @"2.0.22N320", @"18.0" } };
static const struct { NSString *version, *sdk; } kMXAndroid[] = { { @"11", @"30" }, { @"12", @"31" }, { @"13", @"33" }, { @"14", @"34" } };
static int gMXIOS = 0, gMXVision = 0, gMXTV = 0, gMXAndroid = 0;
static void TRMXPickDevice(void) {
    @synchronized ([NSNumber class]) { gMXIOS = arc4random() % 6; gMXVision = arc4random() & 3; gMXTV = arc4random() % 3; gMXAndroid = arc4random() & 3; }
}
static NSString *TRMXUserAgent(int c) {
    int ios, vision, tv, android;
    @synchronized ([NSNumber class]) { ios = gMXIOS; vision = gMXVision; tv = gMXTV; android = gMXAndroid; }
    switch (c) {
        case 5: return [NSString stringWithFormat:@"com.google.ios.youtube/20.10.4 (%@; U; CPU iOS %@ like Mac OS X;)", kMXIOS[ios].model, kMXIOS[ios].uaVersion];
        case 7: return [NSString stringWithFormat:@"Mozilla/5.0 (SMART-TV; Linux; Tizen %@) AppleWebKit/537.36 (KHTML, like Gecko) SamsungBrowser/4.0 Chrome/76.0.3809.146 TV Safari/537.36", kMXTizen[tv]];
        case 3: return [NSString stringWithFormat:@"com.google.android.youtube/20.10.38 (Linux; U; Android %@) gzip", kMXAndroid[android].version];
        case 101: return [NSString stringWithFormat:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/%@ Safari/605.1.15", kMXVision[vision].safari];
        default: return @"Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36";
    }
}

// the original audio only: the players pick the first audio stream, often a dubbed language
static BOOL TRMXAudioIs(NSDictionary *f, NSString *what) {
    NSDictionary *at = [f[@"audioTrack"] isKindOfClass:[NSDictionary class]] ? f[@"audioTrack"] : nil;
    NSString *name = [[at[@"displayName"] description] lowercaseString] ?: @"";
    NSString *url = [f[@"url"] description] ?: @"";
    if ([what isEqualToString:@"original"]) return [name rangeOfString:@"original"].location != NSNotFound || [url rangeOfString:@"acont=original"].location != NSNotFound;
    return [at[@"isAutoDubbed"] respondsToSelector:@selector(boolValue)] && [at[@"isAutoDubbed"] boolValue] ? YES
         : [name rangeOfString:@"dubbed"].location != NSNotFound || [url rangeOfString:@"acont=dubbed"].location != NSNotFound
           || [url rangeOfString:@"acont=descriptive"].location != NSNotFound || [url rangeOfString:@"acont=secondary"].location != NSNotFound;
}
static NSDictionary *TRMXOriginalAudio(NSDictionary *j) {
    NSDictionary *sd = [j isKindOfClass:[NSDictionary class]] && [j[@"streamingData"] isKindOfClass:[NSDictionary class]] ? j[@"streamingData"] : nil;
    NSArray *af = [sd[@"adaptiveFormats"] isKindOfClass:[NSArray class]] ? sd[@"adaptiveFormats"] : nil;
    if (![af count]) return j;
    BOOL anyOriginal = NO;
    for (NSDictionary *f in af) if ([f isKindOfClass:[NSDictionary class]] && [[f[@"mimeType"] description] hasPrefix:@"audio/"] && f[@"audioTrack"] && TRMXAudioIs(f, @"original")) { anyOriginal = YES; break; }
    NSMutableArray *keep = [NSMutableArray array];
    NSUInteger dropped = 0;
    for (NSDictionary *f in af) {
        BOOL audio = [f isKindOfClass:[NSDictionary class]] && [[f[@"mimeType"] description] hasPrefix:@"audio/"] && f[@"audioTrack"];
        if (audio && (anyOriginal ? !TRMXAudioIs(f, @"original") : TRMXAudioIs(f, @"dubbed"))) { dropped++; continue; }
        [keep addObject:f];
    }
    if (!dropped) return j;
    NSMutableDictionary *msd = [[sd mutableCopy] autorelease]; [msd setObject:keep forKey:@"adaptiveFormats"];
    NSMutableDictionary *mj = [[j mutableCopy] autorelease]; [mj setObject:msd forKey:@"streamingData"];
    NSLog(@"[TubeReplacer] audio: original audio kept, %lu dubbed / other-language stream(s) dropped", (unsigned long)dropped);
    return mj;
}

// playable answers the app already got (the tweak's player requests), kept 4 hours: the local stream uses them first
static NSMutableDictionary *gMXRemembered = nil;
static NSDictionary *(^gMXPlayerFinder)(NSString *vid) = nil;
void TRMuxRememberPlayer(NSString *vid, NSDictionary *j, NSString *ua) {
    if (![vid length] || ![j isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *ps = [j objectForKey:@"playabilityStatus"], *sd = [j objectForKey:@"streamingData"];
    if (![ps isKindOfClass:[NSDictionary class]] || ![sd isKindOfClass:[NSDictionary class]] || ![[ps objectForKey:@"status"] isEqual:@"OK"]) return;
    if (![[sd objectForKey:@"adaptiveFormats"] count]) return;
    @synchronized ([NSDate class]) {
        if (!gMXRemembered) gMXRemembered = [[NSMutableDictionary alloc] init];
        if ([gMXRemembered count] > 30) [gMXRemembered removeAllObjects];
        [gMXRemembered setObject:[NSDictionary dictionaryWithObjectsAndKeys:[NSDate date], @"t", ua ?: @"", @"ua", j, @"j", nil] forKey:vid];
    }
}
void TRSetPlayerFinder(NSDictionary *(^finder)(NSString *vid)) {
    @synchronized ([NSDate class]) { [gMXPlayerFinder release]; gMXPlayerFinder = TRMXBlockCopy(finder); }
}
static NSDictionary *TRMXRemembered(NSString *vid, NSString **ua) {
    NSDictionary *e; @synchronized ([NSDate class]) { e = [[[gMXRemembered objectForKey:vid] retain] autorelease]; }
    if (!e || [[NSDate date] timeIntervalSinceDate:e[@"t"]] > 4 * 3600) return nil;
    if (ua) *ua = e[@"ua"];
    return e[@"j"];
}

static NSString *gTRMXVisitor = nil;
static NSDictionary *TRMXCall(NSString *endpoint, NSDictionary *body, int c) {
    NSString *lang = [[NSLocale preferredLanguages] count] ? [[[NSLocale preferredLanguages] objectAtIndex:0] substringToIndex:2] : @"en";
    NSString *gl = [[NSLocale currentLocale] objectForKey:NSLocaleCountryCode] ?: @"US";
    NSMutableDictionary *client = [NSMutableDictionary dictionaryWithObjectsAndKeys:lang, @"hl", gl, @"gl", nil];
    int vision; @synchronized ([NSNumber class]) { vision = gMXVision; }
    if (c == 101) [client addEntriesFromDictionary:@{ @"clientName": @"VISIONOS", @"clientVersion": @"0.1", @"deviceMake": @"Apple", @"deviceModel": @"RealityDevice14,1", @"osName": @"visionOS", @"osVersion": kMXVision[vision].os }];
    else [client addEntriesFromDictionary:@{ @"clientName": @"WEB", @"clientVersion": @"2.20250312.04.00" }];
    @synchronized ([TRHLSSet class]) { if ([gTRMXVisitor length]) client[@"visitorData"] = gTRMXVisitor; }
    NSMutableDictionary *b = [NSMutableDictionary dictionaryWithDictionary:body];
    b[@"context"] = @{ @"client": client };
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"https://www.youtube.com/youtubei/v1/%@?prettyPrint=false", endpoint]]
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20.0];
    [req setHTTPMethod:@"POST"];
    [req setHTTPBody:[NSJSONSerialization dataWithJSONObject:b options:0 error:nil]];
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:TRMXUserAgent(c == 101 ? 101 : 1) forHTTPHeaderField:@"User-Agent"];
    [req setValue:[NSString stringWithFormat:@"%d", c] forHTTPHeaderField:@"X-YouTube-Client-Name"];
    [req setValue:client[@"clientVersion"] forHTTPHeaderField:@"X-YouTube-Client-Version"];
    [req setValue:@"https://www.youtube.com" forHTTPHeaderField:@"Origin"];
    [req setValue:lang forHTTPHeaderField:@"Accept-Language"];
    if (client[@"visitorData"]) [req setValue:client[@"visitorData"] forHTTPHeaderField:@"X-Goog-Visitor-Id"];
    NSData *d = TRMXSend(req, NULL);
    id j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    if (![j isKindOfClass:[NSDictionary class]]) return nil;
    id nv = [j[@"responseContext"] isKindOfClass:[NSDictionary class]] ? j[@"responseContext"][@"visitorData"] : nil;
    if ([nv isKindOfClass:[NSString class]] && [nv length]) @synchronized ([TRHLSSet class]) { if (![gTRMXVisitor isEqualToString:nv]) { [gTRMXVisitor release]; gTRMXVisitor = [nv copy]; } }
    return [endpoint isEqualToString:@"player"] ? TRMXOriginalAudio(j) : j;
}
static NSDictionary *TRBotClient(int c) {
    int ios, vision, tv, android;
    @synchronized ([NSNumber class]) { ios = gMXIOS; vision = gMXVision; tv = gMXTV; android = gMXAndroid; }
    switch (c) {
        case 3: return @{ @"clientName": @"ANDROID", @"clientVersion": @"20.10.38", @"androidSdkVersion": @([kMXAndroid[android].sdk intValue]), @"osName": @"Android", @"osVersion": kMXAndroid[android].version, @"ua": TRMXUserAgent(3) };
        case 5: return @{ @"clientName": @"IOS", @"clientVersion": @"20.10.4", @"deviceMake": @"Apple", @"deviceModel": kMXIOS[ios].model, @"osName": @"iPhone", @"osVersion": kMXIOS[ios].version, @"ua": TRMXUserAgent(5) };
        case 101: return @{ @"clientName": @"VISIONOS", @"clientVersion": @"0.1", @"deviceMake": @"Apple", @"deviceModel": @"RealityDevice14,1", @"osName": @"visionOS", @"osVersion": kMXVision[vision].os, @"ua": TRMXUserAgent(101) };
        case 7: return @{ @"clientName": @"TVHTML5", @"clientVersion": @"7.20250312.16.00", @"platform": @"TV", @"deviceMake": @"Samsung", @"deviceModel": @"SmartTV", @"osName": @"Tizen", @"osVersion": kMXTizen[tv], @"ua": TRMXUserAgent(7) };
        default: return @{ @"clientName": @"WEB", @"clientVersion": @"2.20250312.04.00", @"ua": TRMXUserAgent(1) };
    }
}
static NSString *gTRBotVisitor = nil;
static NSDictionary *TRBotCall(NSString *endpoint, NSDictionary *body, int c, NSString *host) {
    NSMutableDictionary *client = [[TRBotClient(c) mutableCopy] autorelease];
    NSString *ua = [[client[@"ua"] retain] autorelease]; [client removeObjectForKey:@"ua"];
    client[@"hl"] = @"en"; client[@"gl"] = @"US";
    NSString *vd = nil; @synchronized ([NSNull class]) { vd = [[gTRBotVisitor retain] autorelease]; }
    if ([vd length]) client[@"visitorData"] = vd;
    NSMutableDictionary *b = [NSMutableDictionary dictionaryWithDictionary:body ?: @{}];
    b[@"context"] = @{ @"client": client };
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"https://%@/youtubei/v1/%@?prettyPrint=false", host, endpoint]]
                                                     cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20.0];
    [r setHTTPMethod:@"POST"];
    [r setHTTPBody:[NSJSONSerialization dataWithJSONObject:b options:0 error:nil]];
    [r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [r setValue:ua forHTTPHeaderField:@"User-Agent"];
    [r setValue:[NSString stringWithFormat:@"%d", c] forHTTPHeaderField:@"X-YouTube-Client-Name"];
    [r setValue:client[@"clientVersion"] forHTTPHeaderField:@"X-YouTube-Client-Version"];
    [r setValue:@"https://www.youtube.com" forHTTPHeaderField:@"Origin"];
    if ([vd length]) [r setValue:vd forHTTPHeaderField:@"X-Goog-Visitor-Id"];
    [NSURLProtocol setProperty:@YES forKey:@"TRCSkip" inRequest:r];
    NSData *d = TRMXSend(r, NULL);
    id j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    if (![j isKindOfClass:[NSDictionary class]]) return nil;
    id nv = [j[@"responseContext"] isKindOfClass:[NSDictionary class]] ? j[@"responseContext"][@"visitorData"] : nil;
    if ([nv isKindOfClass:[NSString class]] && [nv length]) @synchronized ([NSNull class]) { if (![gTRBotVisitor isEqualToString:nv]) { [gTRBotVisitor release]; gTRBotVisitor = [nv copy]; } }
    return [endpoint isEqualToString:@"player"] ? TRMXOriginalAudio(j) : j;
}
// one player (c) with a fresh visitor id, on both hosts; cached a while per video and player
NSDictionary *TRBotCheckPlayerWith(NSString *vid, int c, NSString **uaOut) {
    if (![vid length]) return nil;
    static NSMutableDictionary *cache = nil; if (!cache) cache = [[NSMutableDictionary alloc] init];
    NSString *key = [NSString stringWithFormat:@"%@|%d", vid, c];
    @synchronized (cache) {
        NSDictionary *e = cache[key];
        if (e && [[NSDate date] timeIntervalSinceDate:e[@"t"]] < 3 * 3600) { if (uaOut) *uaOut = e[@"ua"]; return e[@"j"]; }
    }
    @synchronized ([NSNull class]) { [gTRBotVisitor release]; gTRBotVisitor = nil; }
    TRMXPickDevice();
    TRBotCall(@"visitor_id", @{}, 1, @"www.youtube.com");
    for (NSString *host in @[ @"youtubei.googleapis.com", @"www.youtube.com" ]) {
        NSDictionary *j = TRBotCall(@"player", @{ @"videoId": vid, @"contentCheckOk": @YES, @"racyCheckOk": @YES }, c, host);
        NSDictionary *ps = [j[@"playabilityStatus"] isKindOfClass:[NSDictionary class]] ? j[@"playabilityStatus"] : nil;
        if (TRMuxLogHook) TRMuxLogHook([NSString stringWithFormat:@"local stream player %d on %@ for %@: %@ (%@)", c, host, vid, ps[@"status"] ?: @"no answer", ps[@"reason"] ?: @"-"]);
        if ([ps[@"status"] isEqual:@"OK"] && [j[@"streamingData"] isKindOfClass:[NSDictionary class]]) {
            NSString *ua = TRBotClient(c)[@"ua"];
            @synchronized (cache) { if ([cache count] > 40) [cache removeAllObjects]; cache[key] = @{ @"j": j, @"ua": ua, @"t": [NSDate date] }; }
            TRMuxRememberPlayer(vid, j, ua);
            if (uaOut) *uaOut = ua;
            return j;
        }
    }
    return nil;
}
NSDictionary *TRBotCheckPlayer(NSString *vid, NSString **uaOut) {
    if (![vid length]) return nil;
    static NSMutableDictionary *cache = nil; if (!cache) cache = [[NSMutableDictionary alloc] init];
    @synchronized (cache) {
        NSDictionary *e = cache[vid];
        if (e && [[NSDate date] timeIntervalSinceDate:e[@"t"]] < 3 * 3600) { if (uaOut) *uaOut = e[@"ua"]; return e[@"j"]; }
    }
    @synchronized ([NSNull class]) { [gTRBotVisitor release]; gTRBotVisitor = nil; }
    TRMXPickDevice();
    TRBotCall(@"visitor_id", @{}, 1, @"www.youtube.com");
    for (NSString *host in @[ @"youtubei.googleapis.com", @"www.youtube.com" ]) {
        for (NSNumber *cn in @[ @3, @5, @101, @7 ]) {
            int c = [cn intValue];
            NSDictionary *j = TRBotCall(@"player", @{ @"videoId": vid, @"contentCheckOk": @YES, @"racyCheckOk": @YES }, c, host);
            NSDictionary *ps = [j[@"playabilityStatus"] isKindOfClass:[NSDictionary class]] ? j[@"playabilityStatus"] : nil;
            NSLog(@"[TubeReplacer] bot check fallback %@ client %d on %@: %@ (%@)", vid, c, host, ps[@"status"] ?: @"no answer", ps[@"reason"] ?: @"-");
            if ([ps[@"status"] isEqual:@"OK"] && [j[@"streamingData"] isKindOfClass:[NSDictionary class]]) {
                NSString *ua = TRBotClient(c)[@"ua"];
                @synchronized (cache) { if ([cache count] > 30) [cache removeAllObjects]; cache[vid] = @{ @"j": j, @"ua": ua, @"t": [NSDate date] }; }
                TRMuxRememberPlayer(vid, j, ua);
                if (uaOut) *uaOut = ua;
                return j;
            }
        }
    }
    return nil;
}

// the best H.264 video up to maxH and an AAC audio (both with their index ranges) of a player answer
static int TRQ(NSDictionary *f) { int h = [f[@"height"] intValue], w = [f[@"width"] intValue]; return (w && w < h) ? w : h; } // the quality name (vertical videos: the width)
static BOOL TRPickAV(NSDictionary *j, int maxH, NSDictionary **bvOut, NSDictionary **baOut) {
    NSArray *af = [j[@"streamingData"] isKindOfClass:[NSDictionary class]] ? j[@"streamingData"][@"adaptiveFormats"] : nil;
    NSDictionary *bv = nil, *ba = nil, *low = nil;
    for (NSDictionary *f in ([af isKindOfClass:[NSArray class]] ? af : @[])) {
        if (![f isKindOfClass:[NSDictionary class]] || ![f[@"url"] length] || ![f[@"initRange"] isKindOfClass:[NSDictionary class]] || ![f[@"indexRange"] isKindOfClass:[NSDictionary class]]) continue;
        NSString *mime = f[@"mimeType"];
        if ([mime hasPrefix:@"video/mp4"] && [mime rangeOfString:@"avc1"].location != NSNotFound) {
            if (TRQ(f) <= maxH && (!bv || TRQ(f) > TRQ(bv))) bv = f;
            if (!low || TRQ(f) < TRQ(low)) low = f;
        } else if ([mime hasPrefix:@"audio/mp4"] && [mime rangeOfString:@"mp4a"].location != NSNotFound) {
            if (!ba || [[f[@"itag"] description] isEqualToString:@"140"]) ba = f;
        }
    }
    if (!bv) bv = low; // nothing that small: the smallest there is
    if (bvOut) *bvOut = bv;
    if (baOut) *baOut = ba;
    return bv && ba;
}
// a local HLS stream of the best H.264 rendition up to maxH (+ AAC), or nil
NSString *TRVisionHLS(NSString *vid, int maxH, NSString **why) {
    @try {
        NSDictionary *bv = nil, *ba = nil;
        // the answer the app's own player request already found (no new request, no new bot check)
        NSString *rua = nil;
        NSDictionary *rj = TRMXRemembered(vid, &rua);
        if (!rj) {
            NSDictionary *(^finder)(NSString *); @synchronized ([NSDate class]) { finder = [[gMXPlayerFinder retain] autorelease]; }
            if (finder) { finder(vid); rj = TRMXRemembered(vid, &rua); }
        }
        if (rj && TRPickAV(rj, maxH, &bv, &ba)) {
            NSString *m = TRHLSRemuxCreate(@[ bv ], ba, rua, nil, why);
            if (TRMuxLogHook) TRMuxLogHook([NSString stringWithFormat:@"local stream %@ from the answer already found: %@x%@ itag %@ -> %@", vid, bv[@"width"], bv[@"height"], bv[@"itag"], m ? @"ready" : (why ? *why : @"?")]);
            if (m) return m;
        }
        bv = ba = nil;
        NSString *ua = TRMXUserAgent(101);
        BOOL have; @synchronized ([TRHLSSet class]) { have = [gTRMXVisitor length] > 0; }
        if (!have) { TRMXPickDevice(); ua = TRMXUserAgent(101); TRMXCall(@"visitor_id", @{}, 1); }
        NSDictionary *j = TRMXCall(@"player", @{ @"videoId": vid, @"contentCheckOk": @YES, @"racyCheckOk": @YES }, 101);
        id st = [j[@"playabilityStatus"] isKindOfClass:[NSDictionary class]] ? j[@"playabilityStatus"][@"status"] : nil;
        if (![st isEqual:@"OK"] || !TRPickAV(j, maxH, &bv, &ba)) {
            @synchronized ([TRHLSSet class]) { [gTRMXVisitor release]; gTRMXVisitor = nil; }
            // the bot check: each player with a fresh visitor id until one gives H.264 + AAC
            bv = ba = nil;
            for (NSNumber *cn in @[ @101, @5, @3 ]) {
                NSString *cua = nil;
                NSDictionary *bj = TRBotCheckPlayerWith(vid, [cn intValue], &cua);
                if (bj && TRPickAV(bj, maxH, &bv, &ba)) { ua = cua; break; }
                bv = ba = nil;
            }
        }
        if (!bv || !ba) { if (why) *why = @"no H.264 stream"; return nil; }
        NSString *m = TRHLSRemuxCreate(@[ bv ], ba, ua, nil, why);
        NSLog(@"[TubeReplacer] route HD: %@ %@p -> %@", vid, bv[@"height"], m ?: (why ? *why : @"?"));
        if (TRMuxLogHook) TRMuxLogHook([NSString stringWithFormat:@"local stream %@: %@x%@ itag %@ (asked %dp) -> %@", vid, bv[@"width"], bv[@"height"], bv[@"itag"], maxH, m ? @"ready" : (why ? *why : @"?")]);
        return m;
    } @catch (NSException *e) { if (why) *why = [e reason]; }
    return nil;
}
NSString *TRHLSRemuxCreate(NSArray *videos, NSDictionary *audio, NSString *ua, NSArray **okIndexes, NSString **why);

static NSString *TRRouteHLS(NSString *vid, int rq) {
    static NSMutableDictionary *hd = nil, *hdAt = nil;
    static dispatch_once_t ho; dispatch_once(&ho, ^{ hd = [[NSMutableDictionary alloc] init]; hdAt = [[NSMutableDictionary alloc] init]; });
    NSString *master = nil;
    NSString *hk = [NSString stringWithFormat:@"%@|%d", vid, rq];
    @synchronized (hd) { if (hd[hk] && [[NSDate date] timeIntervalSinceDate:hdAt[hk]] < 3 * 3600) master = [[hd[hk] retain] autorelease]; }
    if (!master) {
        NSString *w = nil;
        master = TRVisionHLS(vid, rq, &w);
        if (master) @synchronized (hd) { hd[hk] = master; hdAt[hk] = [NSDate date]; if ([hd count] > 48) { [hd removeAllObjects]; [hdAt removeAllObjects]; } }
        if (TRMuxLogHook) TRMuxLogHook([NSString stringWithFormat:@"route %@ %dp -> %@", vid, rq, master ? master : (w ?: @"no local stream")]);
    }
    return master;
}

@interface TRMuxConnection : TRHTTPConnection
@end

static NSMutableDictionary *gPlans = nil;
static NSMutableArray *gPlanOrder = nil;

@implementation TRMuxConnection
- (void)processDataChunk:(NSData *)chunk {
    NSMutableData *b = objc_getAssociatedObject(self, "trbody");
    if (!b) { b = [NSMutableData data]; objc_setAssociatedObject(self, "trbody", b, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
    [b appendData:chunk];
}
- (NSObject<TRHTTPResponse> *)httpResponseForMethod:(NSString *)method URI:(NSString *)path {
    if ([path hasPrefix:@"/x/"] && gProxyHandler) {
        // /x/<scheme>/<host>/<path>?<query>: a request of a CFNetwork based app (ASIHTTPRequest, ...) redirected here
        NSString *rest = [path substringFromIndex:3];
        NSRange sl = [rest rangeOfString:@"/"];
        NSString *scheme = sl.location == NSNotFound ? @"http" : [rest substringToIndex:sl.location];
        NSString *after = sl.location == NSNotFound ? rest : [rest substringFromIndex:sl.location + 1];
        NSString *orig = [NSString stringWithFormat:@"%@://%@", scheme, after];
        NSDictionary *r = gProxyHandler(method, orig, [request allHeaderFields], objc_getAssociatedObject(self, "trbody"));
        if (!r) return nil;
        return [[[TRMuxReplyResponse alloc] initWithReply:r] autorelease];
    }
    if ([path hasPrefix:@"/h/"]) return TRHLSResponse(path);
    NSString *p = [[path componentsSeparatedByString:@"?"] objectAtIndex:0];
    NSString *name = [[p lastPathComponent] stringByDeletingPathExtension];
    TRMuxPlan *plan = nil;
    id entry = nil;
    if ([p hasPrefix:@"/r/"]) {
        // stable per-video route (third-party YouTube clients): the stream is resolved on the first request, then served through the chunking proxy
        static NSMutableDictionary *routes = nil, *stamps = nil;
        static NSObject *routeLock = nil;
        static dispatch_once_t ro;
        dispatch_once(&ro, ^{ routes = [[NSMutableDictionary alloc] init]; stamps = [[NSMutableDictionary alloc] init]; routeLock = [[NSObject alloc] init]; });
        NSString *vid = name;
        // the quality: "trq=<height>" in the link (one link per quality in the clients' stream lists); none = 720
        int rq = 720;
        { NSRange qr = [path rangeOfString:@"trq="]; if (qr.location != NSNotFound) rq = [[path substringFromIndex:qr.location + 4] intValue]; }
        if (rq <= 0) rq = 720;
        if (rq != 360) {
            // another quality than the plain 360p file: the route points the player at a local HLS stream of that height
            NSString *master = TRRouteHLS(vid, rq);
            if (master) return [[[TRMuxReplyResponse alloc] initWithReply:@{ @"status": @302, @"location": master, @"type": @"text/plain" }] autorelease];
        }
        TRProxySrc *src = nil;
        if (TRMuxLogHook) TRMuxLogHook([NSString stringWithFormat:@"stream request %@ %@ range=%@", method, path, [request allHeaderFields][@"Range"] ?: @"-"]);
        @synchronized (routeLock) {
            src = routes[vid];
            if (src && [[NSDate date] timeIntervalSinceDate:stamps[vid]] > 7200) { [routes removeObjectForKey:vid]; src = nil; }
            if (!src && gStreamResolver) {
                NSDictionary *r = gStreamResolver(vid);
                NSString *u = r[@"url"];
                if ([u length]) {
                    uint64_t total = [r[@"length"] longLongValue] > 0 ? (uint64_t)[r[@"length"] longLongValue] : ProbeLength(u, r[@"ua"]);
                    if (total) {
                        src = [[[TRProxySrc alloc] init] autorelease];
                        src->url = [u copy]; src->ua = [r[@"ua"] copy]; src->label = [[NSString stringWithFormat:@"route/%@", vid] copy]; src->total = total;
                        NSDictionary *(^res)(NSString *) = gStreamResolver;
                        src->refresh = [^NSString *{ NSDictionary *n = res(vid); return n[@"url"]; } copy];
                        routes[vid] = src; stamps[vid] = [NSDate date];
                        while ([routes count] > 24) { NSString *k = [routes allKeys][0]; [routes removeObjectForKey:k]; [stamps removeObjectForKey:k]; }
                    }
                }
            }
        }
        if (TRMuxLogHook) TRMuxLogHook([NSString stringWithFormat:@"stream %@ -> %@", vid, src ? [NSString stringWithFormat:@"%llu bytes", (unsigned long long)src->total] : @"could not resolve"]);
        if (!src && rq == 360) {
            // no plain 360p file (YouTube gives most players only separate video and audio now): a local 360p stream
            NSString *master = TRRouteHLS(vid, 360);
            if (master) return [[[TRMuxReplyResponse alloc] initWithReply:@{ @"status": @302, @"location": master, @"type": @"text/plain" }] autorelease];
        }
        if (!src) { NSLog(@"[TubeReplacer] route: could not resolve a stream for %@", vid); return nil; }
        return [[[TRProxyResponse alloc] initWithSrc:src connection:self] autorelease];
    }
    NSLog(@"[TubeReplacer] local stream request %@ %@ range=%@ plan=%@", method, path, [request allHeaderFields][@"Range"] ?: @"-", gPlans[name] ? @"yes" : @"no");
    @synchronized([TRMuxConnection class]) { entry = [[gPlans[name] retain] autorelease]; }
    if ([entry isKindOfClass:[TRProxySrc class]]) {
        return [[[TRProxyResponse alloc] initWithSrc:entry connection:self] autorelease];
    } else if ([entry isKindOfClass:[TRMuxJob class]]) {
        TRMuxJob *job = (TRMuxJob *)entry;
        dispatch_semaphore_wait(job->done, dispatch_time(DISPATCH_TIME_NOW, 150 * NSEC_PER_SEC));
        @synchronized (job) { plan = [[job->plan retain] autorelease]; }
        if (!plan) { NSLog(@"[TubeReplacer] mux: local job not ready / failed (%@)", job->why ?: @"timeout"); return nil; }
        @synchronized([TRMuxConnection class]) { for (NSString *k in [gPlans allKeys]) if (gPlans[k] == entry) gPlans[k] = plan; }
    } else if ([entry isKindOfClass:[NSDictionary class]] && entry[@"text"]) {
        return [[[TRMuxTextResponse alloc] initWithText:entry[@"text"] mime:entry[@"mime"]] autorelease];
    } else if ([entry isKindOfClass:[NSDictionary class]]) {
        // lazy entry: built on the first request (a few seconds), then kept
        NSString *why = nil;
        plan = BuildPlan(entry[@"video"], entry[@"audio"], entry[@"ua"], &why);
        if (!plan) { NSLog(@"[TubeReplacer] mux: lazy build failed: %@", why); return nil; }
        @synchronized([TRMuxConnection class]) { gPlans[name] = plan; }
    } else plan = entry;
    if (!plan) return nil;
    return [[[TRMuxResponse alloc] initWithPlan:plan connection:self] autorelease];
}
@end

static void TRMuxCheckServer(NSString *why);
static TRHTTPServer *gServer = nil;
static UInt16 gPort = 0;
static dispatch_semaphore_t gReady;

static NSThread *gServerThread = nil;
static NSTimeInterval gLastServerCheck = 0;

@interface TRMuxRunner : NSObject
+ (void)run:(id)unused;
@end
@implementation TRMuxRunner
+ (void)run:(id)unused {
    @autoreleasepool {
        gServerThread = [[NSThread currentThread] retain];
        gServer = [[TRHTTPServer alloc] init];
        [gServer setConnectionClass:[TRMuxConnection class]];
        NSError *err = nil;
        // a fixed port first: clients that keep stream links (ProTube) would otherwise hold a link to the port of an earlier launch
        BOOL started = NO;
        if ([gServer respondsToSelector:@selector(setPort:)]) { [gServer setPort:38417]; started = [gServer start:&err]; if (!started) [gServer setPort:0]; }
        if (!started && ![gServer start:&err]) NSLog(@"[TubeReplacer] mux: server failed to start: %@", err);
        gPort = [gServer port];
        dispatch_semaphore_signal(gReady);
        NSRunLoop *rl = [NSRunLoop currentRunLoop];
        { Class mp = NSClassFromString(@"NSMachPort"); // iOS 8 CoreFoundation lacks the class symbol the SDK links against
            if (mp) [rl addPort:[mp performSelector:@selector(port)] forMode:NSDefaultRunLoopMode];
            else [NSTimer scheduledTimerWithTimeInterval:1e6 target:[NSNull null] selector:@selector(self) userInfo:nil repeats:YES]; }
        while ([rl runMode:NSDefaultRunLoopMode beforeDate:[NSDate distantFuture]]) {}
    }
}
// on the server's thread: the listening socket again (iOS closes it while the app sleeps in the background), on the same
// port when it can be had (the player holds links to it)
+ (void)restart:(id)unused {
    UInt16 old = gPort;
    [gServer stop];
    NSError *err = nil;
    BOOL ok = NO;
    if (old && [gServer respondsToSelector:@selector(setPort:)]) { [gServer setPort:old]; ok = [gServer start:&err]; }
    if (!ok) {
        if ([gServer respondsToSelector:@selector(setPort:)]) [gServer setPort:0];
        ok = [gServer start:&err];
    }
    if (ok) gPort = [gServer port];
    NSLog(@"[TubeReplacer] local server %@ (port %u%@)", ok ? @"restarted" : @"could not restart", (unsigned)gPort, ok && gPort != old ? @", a new one" : @"");
}
+ (void)reviveLater:(id)unused {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    TRMuxCheckServer(@"app active again");
    [pool drain];
}
+ (void)appActive:(NSNotification *)n {
    [NSThread detachNewThreadSelector:@selector(reviveLater:) toTarget:self withObject:nil];
}
@end

// whether the local server still takes connections; a restart when it doesn't
static void TRMuxCheckServer(NSString *why) {
    if (!gServer || !gServerThread) return;
    gLastServerCheck = [NSDate timeIntervalSinceReferenceDate];
    BOOL alive = NO;
    if (gPort) {
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) return;
        int one = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        int fl = fcntl(fd, F_GETFL, 0);
        fcntl(fd, F_SETFL, fl | O_NONBLOCK);
        struct sockaddr_in sa; memset(&sa, 0, sizeof(sa));
        sa.sin_len = sizeof(sa); sa.sin_family = AF_INET; sa.sin_port = htons(gPort); sa.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        int r = connect(fd, (struct sockaddr *)&sa, sizeof(sa));
        if (r == 0) alive = YES;
        else if (errno == EINPROGRESS) {
            fd_set w; FD_ZERO(&w); FD_SET(fd, &w);
            struct timeval tv = { 1, 0 };
            if (select(fd + 1, NULL, &w, NULL, &tv) == 1) {
                int soerr = 0; socklen_t len = sizeof(soerr);
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &soerr, &len);
                alive = soerr == 0;
            }
        }
        close(fd);
    }
    if (alive) return;
    NSLog(@"[TubeReplacer] local server not answering (%@): restarting it", why);
    [TRMuxRunner performSelector:@selector(restart:) onThread:gServerThread withObject:nil waitUntilDone:YES];
}

static BOOL EnsureServer(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gPlans = [[NSMutableDictionary alloc] init];
        gPlanOrder = [[NSMutableArray alloc] init];
        gReady = dispatch_semaphore_create(0);
        [NSThread detachNewThreadSelector:@selector(run:) toTarget:[TRMuxRunner class] withObject:nil];
        dispatch_semaphore_wait(gReady, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
        gLastServerCheck = [NSDate timeIntervalSinceReferenceDate];
        [[NSNotificationCenter defaultCenter] addObserver:[TRMuxRunner class] selector:@selector(appActive:) name:@"UIApplicationWillEnterForegroundNotification" object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:[TRMuxRunner class] selector:@selector(appActive:) name:@"UIApplicationDidBecomeActiveNotification" object:nil];
    });
    // a link made after a while away: make sure the server is still there first
    if ([NSDate timeIntervalSinceReferenceDate] - gLastServerCheck > 15) TRMuxCheckServer(@"before a new link");
    return gPort != 0;
}

NSDictionary *TRMuxCreate(NSDictionary *video, NSDictionary *audio, NSString *ua, NSString **why) {
    NSString *reason = nil;
    if (!EnsureServer()) { if (why) *why = @"no local server"; return nil; }
    TRMuxPlan *plan = BuildPlan(video, audio, ua, &reason);
    if (!plan) { if (why) *why = reason; return nil; }
    NSString *name = [NSString stringWithFormat:@"%08x%08x", arc4random(), arc4random()];
    @synchronized([TRMuxConnection class]) {
        gPlans[name] = plan; [gPlanOrder addObject:name];
        while ([gPlanOrder count] > 8) { [gPlans removeObjectForKey:gPlanOrder[0]]; [gPlanOrder removeObjectAtIndex:0]; }
    }
    return @{ @"url": [NSString stringWithFormat:@"http://127.0.0.1:%u/m/%@.mp4", gPort, name],
              @"length": @(plan->total) };
}

// Same file, built only when the player asks for it (the quality menu lists several heights; only the one picked is merged).
NSString *TRMuxLazyURL(NSDictionary *video, NSDictionary *audio, NSString *ua) {
    if (!EnsureServer()) return nil;
    NSString *name = [NSString stringWithFormat:@"%08x%08x", arc4random(), arc4random()];
    @synchronized([TRMuxConnection class]) {
        gPlans[name] = @{ @"video": video, @"audio": audio, @"ua": ua ?: @"" };
        [gPlanOrder addObject:name];
        while ([gPlanOrder count] > 12) { [gPlans removeObjectForKey:gPlanOrder[0]]; [gPlanOrder removeObjectAtIndex:0]; }
    }
    return [NSString stringWithFormat:@"http://127.0.0.1:%u/m/%@.mp4", gPort, name];
}

// Runs `job` in the background; the returned URL answers once it has finished (the file is merged from what it returns:
// @{ vinit, vsegs, ainit, asegs } = init segment + fragments of the video and of the audio track).
NSString *TRMuxStartLocalJob(NSString *label, NSDictionary *(^job)(NSString **why)) {
    if (!EnsureServer()) return nil;
    NSString *name = [NSString stringWithFormat:@"%08x%08x", arc4random(), arc4random()];
    TRMuxJob *j = [[[TRMuxJob alloc] init] autorelease];
    @synchronized([TRMuxConnection class]) {
        gPlans[name] = j; [gPlanOrder addObject:name];
        while ([gPlanOrder count] > 12) { [gPlans removeObjectForKey:gPlanOrder[0]]; [gPlanOrder removeObjectAtIndex:0]; }
    }
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSString *why = nil;
        TRMuxPlan *plan = nil;
        @try {
            NSDictionary *r = job(&why);
            if (r) {
                NSString *dir = NSTemporaryDirectory();
                NSString *vp = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"trmux-%@-v.bin", name]];
                NSString *ap = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"trmux-%@-a.bin", name]];
                TRMuxTrack *v = LoadTrackLocal(r[@"vinit"], r[@"vsegs"], vp, &why);
                TRMuxTrack *a = v ? LoadTrackLocal(r[@"ainit"], r[@"asegs"], ap, &why) : nil;
                if (v && a) plan = PlanFromTracks(v, a, @"", &why);
                if (plan) NSLog(@"[TubeReplacer] mux: %@ merged locally (%llu bytes)", label, plan->total);
            }
        } @catch (NSException *e) { why = [e reason]; }
        @synchronized (j) { j->plan = [plan retain]; j->why = [why copy]; j->finished = YES; }
        if (!plan) NSLog(@"[TubeReplacer] mux: %@ local merge failed: %@", label, why ?: @"?");
        dispatch_semaphore_signal(j->done);
    });
    return [NSString stringWithFormat:@"http://127.0.0.1:%u/m/%@.mp4", gPort, name];
}

// Waits up to `seconds` for the job behind a local URL. 1 = merged and ready, -1 = failed, 0 = still running.
int TRMuxJobWait(NSString *url, double seconds) {
    NSString *name = [[[url lastPathComponent] stringByDeletingPathExtension] copy];
    TRMuxJob *job = nil;
    @synchronized([TRMuxConnection class]) { id e = gPlans[name]; job = [e isKindOfClass:[TRMuxJob class]] ? [[e retain] autorelease] : nil; if (!job && e) { [name release]; return 1; } }
    [name release];
    if (!job) return -1;
    NSTimeInterval end = [NSDate timeIntervalSinceReferenceDate] + seconds;
    while ([NSDate timeIntervalSinceReferenceDate] < end) {
        @synchronized (job) { if (job->finished) return job->plan ? 1 : -1; }
        [NSThread sleepForTimeInterval:0.25];
    }
    @synchronized (job) { if (job->finished) return job->plan ? 1 : -1; }
    return 0;
}

// Serves a small text (a rewritten HLS playlist) on 127.0.0.1.
NSString *TRServeText(NSString *ext, NSString *mime, NSString *text) {
    if (!EnsureServer() || !text) return nil;
    NSString *name = [NSString stringWithFormat:@"%08x%08x", arc4random(), arc4random()];
    @synchronized([TRMuxConnection class]) {
        gPlans[name] = @{ @"text": text, @"mime": mime ?: @"text/plain" }; [gPlanOrder addObject:name];
        while ([gPlanOrder count] > 12) { [gPlans removeObjectForKey:gPlanOrder[0]]; [gPlanOrder removeObjectAtIndex:0]; }
    }
    return [NSString stringWithFormat:@"http://127.0.0.1:%u/m/%@.%@", gPort, name, ext];
}

// Serves one plain progressive stream (url) on 127.0.0.1 and fetches it from YouTube in small ranged requests;
// refresh (optional, blocking) returns a fresh stream URL when the old one starts failing. Blocking: call off the main thread.
NSString *TRProxyStream(NSString *url, NSString *ua, long long length, NSString *label, NSString *(^refresh)(void)) {
    if (!EnsureServer() || ![url length]) return nil;
    uint64_t total = length > 0 ? (uint64_t)length : ProbeLength(url, ua);
    if (!total) { NSLog(@"[TubeReplacer] proxy: %@ unknown length, not proxied", label); return nil; }
    TRProxySrc *s = [[[TRProxySrc alloc] init] autorelease];
    s->url = [url copy]; s->ua = [ua copy]; s->label = [label copy]; s->total = total; s->refresh = [refresh copy];
    NSString *name = [NSString stringWithFormat:@"%08x%08x", arc4random(), arc4random()];
    @synchronized([TRMuxConnection class]) {
        gPlans[name] = s; [gPlanOrder addObject:name];
        while ([gPlanOrder count] > 12) { [gPlans removeObjectForKey:gPlanOrder[0]]; [gPlanOrder removeObjectAtIndex:0]; }
    }
    NSLog(@"[TubeReplacer] proxy: %@ serving %llu bytes locally", label, total);
    return [NSString stringWithFormat:@"http://127.0.0.1:%u/m/%@.mp4", gPort, name];
}

// Third-party clients: a stable local URL per video id; `resolver` (blocking) returns @{ url, ua, length } for the real stream.
void TRSetStreamResolver(NSDictionary *(^resolver)(NSString *vid)) {
    [gStreamResolver release];
    gStreamResolver = TRMXBlockCopy(resolver);
}
NSString *TRStreamRouteURL(NSString *vid) {
    if (!EnsureServer() || ![vid length]) return nil;
    return [NSString stringWithFormat:@"http://127.0.0.1:%u/r/%@.mp4", gPort, vid];
}
NSString *TRStreamRouteURLForHeight(NSString *vid, int height) {
    NSString *u = TRStreamRouteURL(vid);
    return (u && height > 0) ? [u stringByAppendingFormat:@"?trq=%d", height] : u;
}

void TRSetProxyHandler(NSDictionary *(^h)(NSString *method, NSString *url, NSDictionary *headers, NSData *body)) {
    [gProxyHandler release];
    gProxyHandler = TRMXBlockCopy(h);
}
// local URL a CFNetwork request for `url` should be sent to instead
NSString *TRProxyURLFor(NSURL *url) {
    if (!EnsureServer()) return nil;
    NSString *abs = [url absoluteString];
    NSRange r = [abs rangeOfString:@"://"];
    if (r.location == NSNotFound) return nil;
    return [NSString stringWithFormat:@"http://127.0.0.1:%u/x/%@/%@", gPort, [abs substringToIndex:r.location], [abs substringFromIndex:r.location + 3]];
}

// TubeX's local stream: a master playlist of the video renditions (+ the audio as its own rendition), whose fragments are
// fetched and turned into MPEG-TS only when the player asks for them. Two small range requests per stream before playback.
NSString *TRHLSRemuxCreate(NSArray *videos, NSDictionary *audio, NSString *ua, NSArray **okIndexes, NSString **why) {
    if (!EnsureServer()) { if (why) *why = @"no local server"; return nil; }
    NSString *w = nil;
    TRHLSTrack *a = TRHLSLoadTrack(audio, ua, NO, &w);
    if (!a) { if (why) *why = [@"audio: " stringByAppendingString:w ?: @"?"]; return nil; }
    a->bitrate = [audio[@"bitrate"] intValue];
    TRHLSSet *set = [[[TRHLSSet alloc] init] autorelease];
    set->audio = [a retain]; set->videos = [[NSMutableArray alloc] init];
    set->segCache = [[NSClassFromString(@"NSCache") alloc] init]; [set->segCache setTotalCostLimit:40 * 1024 * 1024]; // none before iOS 4
    // the renditions' indexes in parallel (one small range request each)
    NSUInteger nvid = [videos count];
    NSMutableArray *loaded = [NSMutableArray array];
    for (NSUInteger i = 0; i < nvid; i++) [loaded addObject:[NSNull null]];
    dispatch_apply(nvid, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^(size_t i) {
        NSString *w2 = nil;
        TRHLSTrack *t = TRHLSLoadTrack(videos[i], ua, YES, &w2);
        @synchronized (loaded) { if (t) loaded[i] = t; }
        if (!t) NSLog(@"[TubeReplacer] remux: %@p skipped: %@", videos[i][@"height"], w2);
    });
    NSMutableArray *ok = [NSMutableArray array];
    for (NSUInteger i = 0; i < nvid; i++) if ([loaded[i] isKindOfClass:[TRHLSTrack class]]) { [set->videos addObject:loaded[i]]; [ok addObject:@(i)]; }
    if (okIndexes) *okIndexes = ok;
    if (![set->videos count]) { if (why) *why = [@"video: " stringByAppendingString:w ?: @"?"]; return nil; }
    NSString *name = [NSString stringWithFormat:@"%08x%08x", arc4random(), arc4random()];
    @synchronized ([TRHLSSet class]) {
        if (!gHLSSets) gHLSSets = [[NSMutableDictionary alloc] init];
        if ([gHLSSets count] > 6) [gHLSSets removeAllObjects];
        gHLSSets[name] = set;
    }
    return [NSString stringWithFormat:@"http://127.0.0.1:%u/h/%@/master.m3u8", gPort, name];
}
