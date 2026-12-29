// See legacy.h: blocks and GCD for iPhone OS 3, the system's own from iOS 4 on.
#define TR_LEGACY_IMPL 1
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <libkern/OSAtomic.h>
#import <dlfcn.h>
#import <sys/time.h>
#import <pthread.h>
#include <stddef.h>
#import "legacy.h"

BOOL TRLegacyNoBlocks = NO, TRLegacyNoGCD = NO;

// ---- the system's functions, when it has them ----
static void *gLibSystem;
static void *(*sys_Block_copy)(const void *);
static void (*sys_Block_release)(const void *);
static void (*sys_Block_object_assign)(void *, const void *, const int);
static void (*sys_Block_object_dispose)(const void *, const int);
static void (*sys_async)(dispatch_queue_t, dispatch_block_t);
static void (*sys_sync)(dispatch_queue_t, dispatch_block_t);
static void (*sys_after)(dispatch_time_t, dispatch_queue_t, dispatch_block_t);
static void (*sys_apply)(size_t, dispatch_queue_t, void (^)(size_t));
static void (*sys_once)(dispatch_once_t *, dispatch_block_t);
static dispatch_time_t (*sys_time)(dispatch_time_t, int64_t);
static dispatch_queue_t (*sys_global)(long, unsigned long);
static dispatch_queue_t (*sys_qcreate)(const char *, dispatch_queue_attr_t);
static void (*sys_release)(void *);
static void (*sys_retain)(void *);
static dispatch_group_t (*sys_gcreate)(void);
static void (*sys_genter)(dispatch_group_t);
static void (*sys_gleave)(dispatch_group_t);
static long (*sys_gwait)(dispatch_group_t, dispatch_time_t);
static void (*sys_gasync)(dispatch_group_t, dispatch_queue_t, dispatch_block_t);
static void (*sys_gnotify)(dispatch_group_t, dispatch_queue_t, dispatch_block_t);
static dispatch_semaphore_t (*sys_screate)(long);
static long (*sys_swait)(dispatch_semaphore_t, dispatch_time_t);
static long (*sys_ssignal)(dispatch_semaphore_t);
static void *sys_main_q;

static void *TRLSym(const char *n) { return gLibSystem ? dlsym(gLibSystem, n) : NULL; }

void TRLegacyInit(void) {
    static int done = 0;
    if (done) return;
    done = 1;
    gLibSystem = dlopen("/usr/lib/libSystem.B.dylib", RTLD_LAZY | RTLD_NOLOAD);
    if (!gLibSystem) gLibSystem = dlopen("/usr/lib/libSystem.B.dylib", RTLD_LAZY);
    sys_Block_copy = (void *(*)(const void *))TRLSym("_Block_copy");
    sys_Block_release = (void (*)(const void *))TRLSym("_Block_release");
    sys_Block_object_assign = (void (*)(void *, const void *, const int))TRLSym("_Block_object_assign");
    sys_Block_object_dispose = (void (*)(const void *, const int))TRLSym("_Block_object_dispose");
    TRLegacyNoBlocks = !(sys_Block_copy && sys_Block_release && sys_Block_object_assign && sys_Block_object_dispose);
    sys_async = TRLSym("dispatch_async"); sys_sync = TRLSym("dispatch_sync"); sys_after = TRLSym("dispatch_after");
    sys_apply = TRLSym("dispatch_apply"); sys_once = TRLSym("dispatch_once"); sys_time = TRLSym("dispatch_time");
    sys_global = TRLSym("dispatch_get_global_queue"); sys_qcreate = TRLSym("dispatch_queue_create");
    sys_release = TRLSym("dispatch_release"); sys_retain = TRLSym("dispatch_retain");
    sys_gcreate = TRLSym("dispatch_group_create"); sys_genter = TRLSym("dispatch_group_enter"); sys_gleave = TRLSym("dispatch_group_leave");
    sys_gwait = TRLSym("dispatch_group_wait"); sys_gasync = TRLSym("dispatch_group_async"); sys_gnotify = TRLSym("dispatch_group_notify");
    sys_screate = TRLSym("dispatch_semaphore_create"); sys_swait = TRLSym("dispatch_semaphore_wait"); sys_ssignal = TRLSym("dispatch_semaphore_signal");
    sys_main_q = TRLSym("_dispatch_main_q");
    TRLegacyNoGCD = TRLegacyNoBlocks || !(sys_async && sys_sync && sys_after && sys_apply && sys_once && sys_time && sys_global && sys_qcreate
                     && sys_release && sys_retain && sys_gcreate && sys_genter && sys_gleave && sys_gwait && sys_gasync && sys_gnotify
                     && sys_screate && sys_swait && sys_ssignal && sys_main_q);
}
__attribute__((constructor)) static void TRLegacyCtor(void) {
    TRLegacyInit();
    if (TRLegacyNoBlocks || TRLegacyNoGCD) NSLog(@"[TubeReplacerClassic] no %@ in this iOS: the tweak's own%@", TRLegacyNoBlocks ? @"blocks / GCD" : @"GCD",
                                                 TRLegacyNoBlocks ? @" block copies and worker threads" : @" worker threads");
}

// ---- blocks (the Block ABI, as the compiler lays them out) ----
enum {
    TRB_REFCOUNT_MASK = 0xfffe, TRB_NEEDS_FREE = (1 << 24), TRB_HAS_COPY_DISPOSE = (1 << 25), TRB_IS_GLOBAL = (1 << 28),
    TRB_FIELD_IS_OBJECT = 3, TRB_FIELD_IS_BLOCK = 7, TRB_FIELD_IS_BYREF = 8, TRB_FIELD_IS_WEAK = 16, TRB_BYREF_CALLER = 128
};
struct TRBlockDesc { unsigned long reserved, size; void (*copy)(void *dst, const void *src); void (*dispose)(const void *); };
struct TRBlock { void *isa; volatile int32_t flags; int reserved; void (*invoke)(void *, ...); struct TRBlockDesc *descriptor; };
struct TRByref { void *isa; struct TRByref *forwarding; volatile int32_t flags; int size; void (*keep)(struct TRByref *, struct TRByref *); void (*destroy)(struct TRByref *); };

// the class of the tweak's own heap blocks: they can be retained, released, autoreleased and kept in collections
@interface TRLHeapBlock : NSObject
@end
@implementation TRLHeapBlock
- (id)retain { return (id)TRBlockCopyImpl(self); }
- (oneway void)release { TRBlockReleaseImpl(self); }
- (id)copy { return (id)TRBlockCopyImpl(self); }
- (id)copyWithZone:(NSZone *)z { return (id)TRBlockCopyImpl(self); }
- (NSUInteger)retainCount { return (NSUInteger)((((struct TRBlock *)self)->flags & TRB_REFCOUNT_MASK) / 2); }
@end

static void *TROwnBlockCopy(const void *arg) {
    if (!arg) return NULL;
    struct TRBlock *b = (struct TRBlock *)arg;
    if (b->flags & TRB_NEEDS_FREE) { OSAtomicAdd32Barrier(2, &b->flags); return b; }
    // a stack block, or a global one (it has no class either on iOS 3): a heap copy with a class
    struct TRBlock *r = (struct TRBlock *)malloc(b->descriptor->size);
    if (!r) return NULL;
    memmove(r, b, b->descriptor->size);
    r->flags = (b->flags & ~(TRB_REFCOUNT_MASK | TRB_IS_GLOBAL)) | TRB_NEEDS_FREE | 2;
    r->isa = (void *)objc_getClass("TRLHeapBlock");
    if ((b->flags & TRB_HAS_COPY_DISPOSE) && !(b->flags & TRB_IS_GLOBAL)) b->descriptor->copy(r, b);
    return r;
}
static void TROwnBlockRelease(const void *arg) {
    struct TRBlock *b = (struct TRBlock *)arg;
    if (!b || !(b->flags & TRB_NEEDS_FREE)) return;
    if (OSAtomicAdd32Barrier(-2, &b->flags) & TRB_REFCOUNT_MASK) return;
    if (b->flags & TRB_HAS_COPY_DISPOSE) b->descriptor->dispose(b);
    free(b);
}
void *TRBlockCopyImpl(const void *block) {
    if (!block) return NULL;
    TRLegacyInit();
    return TRLegacyNoBlocks ? TROwnBlockCopy(block) : sys_Block_copy(block);
}
void TRBlockReleaseImpl(const void *block) {
    if (!block) return;
    TRLegacyInit();
    if (TRLegacyNoBlocks) TROwnBlockRelease(block); else sys_Block_release(block);
}
static struct TRByref *TRByrefCopy(struct TRByref *src) {
    if (src->forwarding->flags & TRB_NEEDS_FREE) { OSAtomicAdd32Barrier(2, &src->forwarding->flags); return src->forwarding; }
    struct TRByref *c = (struct TRByref *)malloc(src->size);
    c->isa = NULL;
    c->flags = src->flags | TRB_NEEDS_FREE | 4; // one for the stack's forwarding, one for the caller
    c->forwarding = c;
    src->forwarding = c;
    c->size = src->size;
    if (src->flags & TRB_HAS_COPY_DISPOSE) {
        c->keep = src->keep; c->destroy = src->destroy;
        src->keep(c, src);
    } else { size_t h = offsetof(struct TRByref, keep); memmove((char *)c + h, (char *)src + h, src->size - h); }
    return c;
}
static void TRByrefRelease(struct TRByref *b) {
    b = b->forwarding;
    if (!(b->flags & TRB_NEEDS_FREE)) return;
    if (OSAtomicAdd32Barrier(-2, &b->flags) & TRB_REFCOUNT_MASK) return;
    if (b->flags & TRB_HAS_COPY_DISPOSE) b->destroy(b);
    free(b);
}
// The compiler's copy / dispose helpers call these: the tweak's own definitions (no import that iOS 3 lacks), which hand
// over to the system's when it has them.
void _Block_object_assign(void *dest, const void *object, const int flags) {
    TRLegacyInit();
    if (!TRLegacyNoBlocks) { sys_Block_object_assign(dest, object, flags); return; }
    if (flags & TRB_BYREF_CALLER) { *(const void **)dest = object; return; } // __block objects are not retained (manual retain / release)
    switch (flags & 0xf) {
        case TRB_FIELD_IS_BYREF: *(void **)dest = TRByrefCopy((struct TRByref *)object); break;
        case TRB_FIELD_IS_BLOCK: *(void **)dest = TROwnBlockCopy(object); break;
        case TRB_FIELD_IS_OBJECT: *(const void **)dest = object; if (!(flags & TRB_FIELD_IS_WEAK)) [(id)object retain]; break;
        default: *(const void **)dest = object; break;
    }
}
void _Block_object_dispose(const void *object, const int flags) {
    TRLegacyInit();
    if (!TRLegacyNoBlocks) { sys_Block_object_dispose(object, flags); return; }
    if (flags & TRB_BYREF_CALLER) return;
    switch (flags & 0xf) {
        case TRB_FIELD_IS_BYREF: TRByrefRelease((struct TRByref *)object); break;
        case TRB_FIELD_IS_BLOCK: TROwnBlockRelease(object); break;
        case TRB_FIELD_IS_OBJECT: if (!(flags & TRB_FIELD_IS_WEAK)) [(id)object release]; break;
        default: break;
    }
}

// ---- GCD without GCD: threads ----
static uint64_t TRLNow(void) { struct timeval tv; gettimeofday(&tv, NULL); return (uint64_t)tv.tv_sec * NSEC_PER_SEC + (uint64_t)tv.tv_usec * NSEC_PER_USEC; }
static NSDate *TRLDateFor(dispatch_time_t t) {
    if (t == DISPATCH_TIME_FOREVER) return [NSDate distantFuture];
    if (t == DISPATCH_TIME_NOW) return [NSDate date];
    int64_t d = (int64_t)(t - TRLNow());
    return [NSDate dateWithTimeIntervalSinceNow:(double)d / NSEC_PER_SEC];
}

@interface TRLegacyGroup : NSObject { @public NSCondition *cond; long count; }
@end
@implementation TRLegacyGroup
- (id)init { if ((self = [super init])) cond = [[NSCondition alloc] init]; return self; }
- (void)dealloc { [cond release]; [super dealloc]; }
@end
@interface TRLegacySemaphore : NSObject { @public NSCondition *cond; long value; }
@end
@implementation TRLegacySemaphore
- (id)init { if ((self = [super init])) cond = [[NSCondition alloc] init]; return self; }
- (void)dealloc { [cond release]; [super dealloc]; }
@end

@class TRLegacySerialWorker;
@interface TRLegacyRun : NSObject {
@public
    void *blk;                     // the tweak's heap copy (released when done), or a caller's block for the synchronous calls
    double delay;
    BOOL finished, indexed, owned;
    size_t index;
    TRLegacyGroup *group;
    TRLegacySerialWorker *serial;
}
- (void)run;
@end
@interface TRLegacySerialWorker : NSObject {
@public
    NSMutableArray *q;
    NSCondition *cond;
    NSThread *thread;
}
- (void)add:(TRLegacyRun *)r;
@end

static id gTRLMain, gTRLGlobal;

@implementation TRLegacyRun
- (void)dealloc {
    if (owned && blk) TRBlockReleaseImpl(blk);
    [group release];
    [super dealloc];
}
- (void)run {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    @try {
        if (indexed) ((void (^)(size_t))blk)(index); else ((void (^)(void))blk)();
    } @catch (NSException *e) { NSLog(@"[TubeReplacerClassic] queued block threw %@", e); }
    if (group) { [group->cond lock]; group->count--; [group->cond broadcast]; [group->cond unlock]; }
    finished = YES;
    [pool drain];
}
- (void)runOnThread {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    if (delay > 0) [NSThread sleepForTimeInterval:delay];
    [self run];
    [pool drain];
}
- (void)delayThenMain {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    if (delay > 0) [NSThread sleepForTimeInterval:delay];
    [self performSelectorOnMainThread:@selector(run) withObject:nil waitUntilDone:NO];
    [pool drain];
}
- (void)delayThenSerial {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    if (delay > 0) [NSThread sleepForTimeInterval:delay];
    delay = 0;
    [serial add:self];
    [pool drain];
}
@end

@implementation TRLegacySerialWorker
- (id)init {
    if ((self = [super init])) {
        q = [[NSMutableArray alloc] init];
        cond = [[NSCondition alloc] init];
        thread = [[NSThread alloc] initWithTarget:self selector:@selector(loop) object:nil];
        [thread start];
    }
    return self;
}
- (void)loop {
    for (;;) {
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        [cond lock];
        while (![q count]) [cond wait];
        TRLegacyRun *r = [[q objectAtIndex:0] retain];
        [q removeObjectAtIndex:0];
        [cond unlock];
        [r run];
        [cond lock]; [cond broadcast]; [cond unlock];
        [r release];
        [pool drain];
    }
}
- (void)add:(TRLegacyRun *)r { [cond lock]; [q addObject:r]; [cond signal]; [cond unlock]; }
@end

static void TRLEnsureSentinels(void) {
    @synchronized ([TRLegacyRun class]) {
        if (!gTRLMain) gTRLMain = [[NSObject alloc] init];
        if (!gTRLGlobal) gTRLGlobal = [[NSObject alloc] init];
    }
}
static TRLegacyRun *TRLRunFor(const void *block, BOOL copy) {
    TRLegacyRun *r = [[[TRLegacyRun alloc] init] autorelease];
    r->blk = copy ? TRBlockCopyImpl(block) : (void *)block;
    r->owned = copy;
    return r;
}
static void TRLStart(TRLegacyRun *r, dispatch_queue_t q) {
    id qo = (id)q;
    if (qo == gTRLMain) {
        if (r->delay > 0) [NSThread detachNewThreadSelector:@selector(delayThenMain) toTarget:r withObject:nil];
        else [r performSelectorOnMainThread:@selector(run) withObject:nil waitUntilDone:NO];
    } else if ([qo isKindOfClass:[TRLegacySerialWorker class]]) {
        r->serial = (TRLegacySerialWorker *)qo;
        if (r->delay > 0) [NSThread detachNewThreadSelector:@selector(delayThenSerial) toTarget:r withObject:nil];
        else [(TRLegacySerialWorker *)qo add:r];
    } else [NSThread detachNewThreadSelector:@selector(runOnThread) toTarget:r withObject:nil];
}

dispatch_queue_t TRL_get_main_queue(void) {
    TRLegacyInit();
    if (!TRLegacyNoGCD) return (dispatch_queue_t)sys_main_q;
    TRLEnsureSentinels();
    return (dispatch_queue_t)gTRLMain;
}
dispatch_queue_t TRL_dispatch_get_global_queue(long priority, unsigned long flags) {
    TRLegacyInit();
    if (!TRLegacyNoGCD) return sys_global(priority, flags);
    TRLEnsureSentinels();
    return (dispatch_queue_t)gTRLGlobal;
}
dispatch_queue_t TRL_dispatch_queue_create(const char *label, dispatch_queue_attr_t attr) {
    TRLegacyInit();
    if (!TRLegacyNoGCD) return sys_qcreate(label, attr);
    return (dispatch_queue_t)[[TRLegacySerialWorker alloc] init];
}
void TRL_dispatch_async(dispatch_queue_t q, dispatch_block_t block) {
    TRLegacyInit();
    if (!TRLegacyNoGCD) { sys_async(q, block); return; }
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    TRLStart(TRLRunFor(block, YES), q);
    [pool drain];
}
void TRL_dispatch_sync(dispatch_queue_t q, dispatch_block_t block) {
    TRLegacyInit();
    if (!TRLegacyNoGCD) { sys_sync(q, block); return; }
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    id qo = (id)q;
    TRLegacyRun *r = TRLRunFor(block, NO);
    if (qo == gTRLMain && ![NSThread isMainThread]) [r performSelectorOnMainThread:@selector(run) withObject:nil waitUntilDone:YES];
    else if ([qo isKindOfClass:[TRLegacySerialWorker class]] && [NSThread currentThread] != ((TRLegacySerialWorker *)qo)->thread) {
        TRLegacySerialWorker *w = (TRLegacySerialWorker *)qo;
        [w add:r];
        [w->cond lock];
        while (!r->finished) [w->cond wait];
        [w->cond unlock];
    } else [r run];
    [pool drain];
}
void TRL_dispatch_after(dispatch_time_t when, dispatch_queue_t q, dispatch_block_t block) {
    TRLegacyInit();
    if (!TRLegacyNoGCD) { sys_after(when, q, block); return; }
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    TRLegacyRun *r = TRLRunFor(block, YES);
    double d = [TRLDateFor(when) timeIntervalSinceNow];
    r->delay = d > 0 ? d : 0;
    TRLStart(r, q);
    [pool drain];
}
void TRL_dispatch_apply(size_t n, dispatch_queue_t q, void (^block)(size_t)) {
    TRLegacyInit();
    if (!TRLegacyNoGCD) { sys_apply(n, q, block); return; }
    for (size_t i = 0; i < n; i++) {
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        @try { block(i); } @catch (NSException *e) { NSLog(@"[TubeReplacerClassic] queued block threw %@", e); }
        [pool drain];
    }
}
void TRL_dispatch_once(dispatch_once_t *pred, dispatch_block_t block) {
    TRLegacyInit();
    if (!TRLegacyNoGCD) { sys_once(pred, block); return; }
    static pthread_mutex_t m = PTHREAD_MUTEX_INITIALIZER;
    if (*pred == ~0l) return;
    pthread_mutex_lock(&m);
    if (*pred != ~0l) { block(); *pred = ~0l; }
    pthread_mutex_unlock(&m);
}
dispatch_time_t TRL_dispatch_time(dispatch_time_t when, int64_t delta) {
    TRLegacyInit();
    if (!TRLegacyNoGCD) return sys_time(when, delta);
    if (when == DISPATCH_TIME_FOREVER) return DISPATCH_TIME_FOREVER;
    uint64_t base = when == DISPATCH_TIME_NOW ? TRLNow() : when;
    return (dispatch_time_t)(base + delta);
}
void TRL_dispatch_release(void *o) {
    if (!o) return;
    TRLegacyInit();
    if (!TRLegacyNoGCD) { sys_release(o); return; }
    if ((id)o == gTRLMain || (id)o == gTRLGlobal) return;
    [(id)o release];
}
void TRL_dispatch_retain(void *o) {
    if (!o) return;
    TRLegacyInit();
    if (!TRLegacyNoGCD) { sys_retain(o); return; }
    if ((id)o == gTRLMain || (id)o == gTRLGlobal) return;
    [(id)o retain];
}
dispatch_group_t TRL_dispatch_group_create(void) {
    TRLegacyInit();
    if (!TRLegacyNoGCD) return sys_gcreate();
    return (dispatch_group_t)[[TRLegacyGroup alloc] init];
}
void TRL_dispatch_group_enter(dispatch_group_t g) {
    TRLegacyInit();
    if (!TRLegacyNoGCD) { sys_genter(g); return; }
    TRLegacyGroup *lg = (TRLegacyGroup *)g;
    [lg->cond lock]; lg->count++; [lg->cond unlock];
}
void TRL_dispatch_group_leave(dispatch_group_t g) {
    TRLegacyInit();
    if (!TRLegacyNoGCD) { sys_gleave(g); return; }
    TRLegacyGroup *lg = (TRLegacyGroup *)g;
    [lg->cond lock]; lg->count--; [lg->cond broadcast]; [lg->cond unlock];
}
long TRL_dispatch_group_wait(dispatch_group_t g, dispatch_time_t timeout) {
    TRLegacyInit();
    if (!TRLegacyNoGCD) return sys_gwait(g, timeout);
    TRLegacyGroup *lg = (TRLegacyGroup *)g;
    NSDate *until = TRLDateFor(timeout);
    long r = 0;
    [lg->cond lock];
    while (lg->count > 0) if (![lg->cond waitUntilDate:until]) { r = lg->count > 0 ? 1 : 0; break; }
    [lg->cond unlock];
    return r;
}
void TRL_dispatch_group_async(dispatch_group_t g, dispatch_queue_t q, dispatch_block_t block) {
    TRLegacyInit();
    if (!TRLegacyNoGCD) { sys_gasync(g, q, block); return; }
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    TRLegacyGroup *lg = (TRLegacyGroup *)g;
    [lg->cond lock]; lg->count++; [lg->cond unlock];
    TRLegacyRun *r = TRLRunFor(block, YES);
    r->group = [lg retain];
    TRLStart(r, q);
    [pool drain];
}
@interface TRLegacyNotify : NSObject { @public TRLegacyGroup *g; TRLegacyRun *r; dispatch_queue_t q; }
@end
@implementation TRLegacyNotify
- (void)wait {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    TRL_dispatch_group_wait((dispatch_group_t)g, DISPATCH_TIME_FOREVER);
    TRLStart(r, q);
    [g release]; [r release];
    [pool drain];
}
@end
void TRL_dispatch_group_notify(dispatch_group_t g, dispatch_queue_t q, dispatch_block_t block) {
    TRLegacyInit();
    if (!TRLegacyNoGCD) { sys_gnotify(g, q, block); return; }
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    TRLegacyNotify *n = [[[TRLegacyNotify alloc] init] autorelease];
    n->g = [(TRLegacyGroup *)g retain]; n->r = [TRLRunFor(block, YES) retain]; n->q = q;
    [NSThread detachNewThreadSelector:@selector(wait) toTarget:n withObject:nil];
    [pool drain];
}
dispatch_semaphore_t TRL_dispatch_semaphore_create(long value) {
    TRLegacyInit();
    if (!TRLegacyNoGCD) return sys_screate(value);
    TRLegacySemaphore *s = [[TRLegacySemaphore alloc] init];
    s->value = value;
    return (dispatch_semaphore_t)s;
}
long TRL_dispatch_semaphore_wait(dispatch_semaphore_t sem, dispatch_time_t timeout) {
    TRLegacyInit();
    if (!TRLegacyNoGCD) return sys_swait(sem, timeout);
    TRLegacySemaphore *s = (TRLegacySemaphore *)sem;
    NSDate *until = TRLDateFor(timeout);
    long r = 0;
    [s->cond lock];
    while (s->value <= 0) if (![s->cond waitUntilDate:until]) { if (s->value <= 0) r = 1; break; }
    if (!r) s->value--;
    [s->cond unlock];
    return r;
}
long TRL_dispatch_semaphore_signal(dispatch_semaphore_t sem) {
    TRLegacyInit();
    if (!TRLegacyNoGCD) return sys_ssignal(sem);
    TRLegacySemaphore *s = (TRLegacySemaphore *)sem;
    [s->cond lock]; s->value++; [s->cond signal]; [s->cond unlock];
    return 0;
}
