// iOS 3 support for the Classic plug-in (the Apple YouTube app of iPhone OS 3.1 - 6).
//
// iPhone OS 3 has neither blocks nor GCD (both came with iOS 4). Included into every Classic source with -include:
// every dispatch_* call goes through TRL_* (legacy.m), which uses the system's GCD when there is one and otherwise
// runs the work on threads of its own (TRLegacyRun / TRLegacySerialWorker). Blocks are copied with TRBlockCopy
// (the system's _Block_copy, or legacy.m's own copy when there is none), never with -copy, because a block literal
// has no class on iOS 3 and cannot receive messages until it has been copied.
#ifndef TR_LEGACY_H
#define TR_LEGACY_H
#ifdef __OBJC__

#include <dispatch/dispatch.h>
#include <Block.h>

#ifdef __cplusplus
extern "C" {
#endif
extern BOOL TRLegacyNoBlocks;   // no block runtime (iPhone OS 3 without one installed)
extern BOOL TRLegacyNoGCD;      // no GCD: the dispatch calls run on the tweak's own threads
void *TRBlockCopyImpl(const void *block);
void TRBlockReleaseImpl(const void *block);
void TRLegacyInit(void);

dispatch_queue_t TRL_get_main_queue(void);
dispatch_queue_t TRL_dispatch_get_global_queue(long priority, unsigned long flags);
dispatch_queue_t TRL_dispatch_queue_create(const char *label, dispatch_queue_attr_t attr);
void TRL_dispatch_async(dispatch_queue_t q, dispatch_block_t block);
void TRL_dispatch_sync(dispatch_queue_t q, dispatch_block_t block);
void TRL_dispatch_after(dispatch_time_t when, dispatch_queue_t q, dispatch_block_t block);
void TRL_dispatch_apply(size_t n, dispatch_queue_t q, void (^block)(size_t));
void TRL_dispatch_once(dispatch_once_t *pred, dispatch_block_t block);
dispatch_time_t TRL_dispatch_time(dispatch_time_t when, int64_t delta);
void TRL_dispatch_release(void *o);
void TRL_dispatch_retain(void *o);
dispatch_group_t TRL_dispatch_group_create(void);
void TRL_dispatch_group_enter(dispatch_group_t g);
void TRL_dispatch_group_leave(dispatch_group_t g);
long TRL_dispatch_group_wait(dispatch_group_t g, dispatch_time_t timeout);
void TRL_dispatch_group_async(dispatch_group_t g, dispatch_queue_t q, dispatch_block_t block);
void TRL_dispatch_group_notify(dispatch_group_t g, dispatch_queue_t q, dispatch_block_t block);
dispatch_semaphore_t TRL_dispatch_semaphore_create(long value);
long TRL_dispatch_semaphore_wait(dispatch_semaphore_t s, dispatch_time_t timeout);
long TRL_dispatch_semaphore_signal(dispatch_semaphore_t s);
#ifdef __cplusplus
}
#endif

#ifndef TR_LEGACY_IMPL
#undef dispatch_get_main_queue
#define dispatch_get_main_queue() TRL_get_main_queue()
#define dispatch_get_global_queue TRL_dispatch_get_global_queue
#define dispatch_queue_create TRL_dispatch_queue_create
#define dispatch_async TRL_dispatch_async
#define dispatch_sync TRL_dispatch_sync
#define dispatch_after TRL_dispatch_after
#define dispatch_apply TRL_dispatch_apply
#undef dispatch_once
#define dispatch_once TRL_dispatch_once
#define dispatch_time TRL_dispatch_time
#define dispatch_release(o) TRL_dispatch_release((void *)(o))
#define dispatch_retain(o) TRL_dispatch_retain((void *)(o))
#define dispatch_group_create TRL_dispatch_group_create
#define dispatch_group_enter TRL_dispatch_group_enter
#define dispatch_group_leave TRL_dispatch_group_leave
#define dispatch_group_wait TRL_dispatch_group_wait
#define dispatch_group_async TRL_dispatch_group_async
#define dispatch_group_notify TRL_dispatch_group_notify
#define dispatch_semaphore_create TRL_dispatch_semaphore_create
#define dispatch_semaphore_wait TRL_dispatch_semaphore_wait
#define dispatch_semaphore_signal TRL_dispatch_semaphore_signal
#undef Block_copy
#undef Block_release
#define Block_copy(b) ((__typeof__(b))TRBlockCopyImpl((const void *)(b)))
#define Block_release(b) TRBlockReleaseImpl((const void *)(b))
#endif

// a block kept past the call that got it: [[b copy] autorelease] without messaging the literal
#define TRBlockKeep(b) ((__typeof__(b))[(id)TRBlockCopyImpl((const void *)(b)) autorelease])

#endif // __OBJC__
#endif
