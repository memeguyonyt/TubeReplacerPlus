// Re-signed installs of 13.x have no keychain entitlement, so SecItem* fail with -34018 (errSecMissingEntitlement) and
// the signed-in account is never stored. When that happens, keep the items in a plist inside the app's sandbox instead.
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <substrate.h>
#include "general.h"
#import <objc/runtime.h>

static NSLock *gKCLock;
BOOL gTRKCFrozen = NO; // set while signing out: nothing may be stored or read any more
static NSString *KCPath(void) { return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Preferences/dev.preloading.tubereplacer.keychain.plist"]; }
static NSMutableArray *KCLoad(void) {
    NSArray *a = [NSArray arrayWithContentsOfFile:KCPath()];
    NSMutableArray *m = [NSMutableArray array];
    for (NSDictionary *d in a) [m addObject:[[d mutableCopy] autorelease]];
    return m;
}
static void KCSave(NSArray *items) { [items writeToFile:KCPath() atomically:YES]; }
static NSArray *KCIdKeys(void) { return @[ (id)kSecClass, (id)kSecAttrService, (id)kSecAttrAccount, (id)kSecAttrServer, (id)kSecAttrLabel, (id)kSecAttrGeneric ]; }
static BOOL KCMatches(NSDictionary *item, NSDictionary *q) {
    for (id k in KCIdKeys()) {
        id want = q[k]; if (!want) continue;
        if (![item[k] isEqual:want]) return NO;
    }
    return YES;
}
static NSDictionary *KCOnlyAttrs(NSDictionary *d) {
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    for (id k in d) {
        NSString *ks = k;
        if (![ks isKindOfClass:[NSString class]]) continue;
        if ([ks hasPrefix:@"r_"] || [ks hasPrefix:@"m_"] || [ks isEqualToString:@"u_OpPrompt"]) continue;
        id v = d[k];
        // only what a plist can hold (access control objects and the like cannot be mirrored)
        if ([v isKindOfClass:[NSString class]] || [v isKindOfClass:[NSData class]] || [v isKindOfClass:[NSNumber class]] || [v isKindOfClass:[NSDate class]]) m[k] = v;
    }
    return m;
}

// Every item is mirrored into the app's own plist; the real keychain stays the first choice. Re-signed installs lose
// access to (or never get) the keychain, which logged the account out on every launch.
static OSStatus (*orig_add)(CFDictionaryRef, CFTypeRef *);
static OSStatus (*orig_copy)(CFDictionaryRef, CFTypeRef *);
static OSStatus (*orig_update)(CFDictionaryRef, CFDictionaryRef);
static OSStatus (*orig_delete)(CFDictionaryRef);

static void KCMirrorStore(NSDictionary *a) {
    [gKCLock lock];
    NSMutableArray *items = KCLoad(); BOOL replaced = NO;
    for (NSInteger i = 0; i < (NSInteger)[items count]; i++) if (KCMatches(items[i], a)) { items[i] = [[a mutableCopy] autorelease]; replaced = YES; break; }
    if (!replaced) [items addObject:a];
    KCSave(items);
    [gKCLock unlock];
}


// Items the person removed on purpose (account removal / sign-out). The app keeps refreshing the tokens of the account it still holds in
// memory and writes the item again, which brought removed accounts back after a relaunch: remember them and refuse those writes.
extern BOOL TRRemovingNow(void);
static NSMutableSet *gKCTomb = nil;
static NSString *KCTombPath(void) { return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Preferences/dev.preloading.tubereplacer.kctomb.plist"]; }
static NSString *KCTombKey(NSDictionary *d) {
    id s = d[(id)kSecAttrService], a = d[(id)kSecAttrAccount];
    if (!s && !a) return nil;
    return [NSString stringWithFormat:@"%@|%@", s ?: @"", a ?: @""];
}
static NSMutableSet *KCTombSet(void) {
    @synchronized ([NSNumber class]) {
        if (!gKCTomb) gKCTomb = [[NSMutableSet alloc] initWithArray:[NSArray arrayWithContentsOfFile:KCTombPath()] ?: @[]];
        return gKCTomb;
    }
}
static void KCTombAdd(NSString *key) { if (!key) return; @synchronized ([NSNumber class]) { [KCTombSet() addObject:key]; [[gKCTomb allObjects] writeToFile:KCTombPath() atomically:YES]; } NSLog(@"[TubeReplacer] keychain fallback: item removed for good (%@)", key); }
static BOOL KCTombed(NSDictionary *d) { NSString *k = KCTombKey(d); return k && [KCTombSet() containsObject:k]; }
void TRKCClearTombstones(void) { @synchronized ([NSNumber class]) { [KCTombSet() removeAllObjects]; [[NSFileManager defaultManager] removeItemAtPath:KCTombPath() error:nil]; } }

static OSStatus KCAdd(CFDictionaryRef attrs, CFTypeRef *result, OSStatus (^real)(void)) {
    if (gTRKCFrozen || KCTombed((NSDictionary *)attrs)) { if (result) *result = NULL; return errSecSuccess; }
    OSStatus r = real();
    NSDictionary *a = KCOnlyAttrs((NSDictionary *)attrs);
    // an old item the (re-signed) app can no longer read blocks the add with "duplicate": keep the new value in the app's copy anyway
    if (r == errSecDuplicateItem) {
        if (a[(id)kSecValueData]) KCMirrorStore(a);
        // 14.x writes the identity with a plain add: an item left by an earlier attempt must be replaced, or the sign-in is dropped
        NSMutableDictionary *q = [NSMutableDictionary dictionary];
        for (id k in @[ (id)kSecClass, (id)kSecAttrService, (id)kSecAttrAccount, (id)kSecAttrAccessGroup, (id)kSecAttrGeneric, (id)(&kSecAttrSynchronizable ? kSecAttrSynchronizable : kSecAttrService) ]) if (((NSDictionary *)attrs)[k]) q[k] = ((NSDictionary *)attrs)[k];
        NSMutableDictionary *u = [NSMutableDictionary dictionaryWithDictionary:(NSDictionary *)attrs];
        for (id k in @[ (id)kSecClass, (id)kSecAttrAccessGroup, (id)(&kSecAttrSynchronizable ? kSecAttrSynchronizable : kSecReturnData), (id)kSecReturnData, (id)kSecReturnAttributes, (id)kSecReturnRef, (id)kSecReturnPersistentRef ]) [u removeObjectForKey:k];
        OSStatus ur = SecItemUpdate((CFDictionaryRef)q, (CFDictionaryRef)u);
        NSLog(@"[TubeReplacer] keychain fallback: duplicate (%@ / %@), update -> %d", q[(id)kSecAttrService], q[(id)kSecAttrAccount], (int)ur);
        if (ur != errSecSuccess) {
            SecItemDelete((CFDictionaryRef)q);
            OSStatus r2 = real();
            NSLog(@"[TubeReplacer] keychain fallback: duplicate replaced by delete+add -> %d", (int)r2);
            ur = r2;
        }
        if (ur == errSecSuccess) { if (result) *result = NULL; return errSecSuccess; }
        return r;
    }
    if (r == errSecSuccess) { if (a[(id)kSecValueData]) KCMirrorStore(a); return r; }
    KCMirrorStore(a);
    NSLog(@"[TubeReplacer] keychain fallback: SecItemAdd failed (%d), stored item (%@ / %@) in the app instead", (int)r, a[(id)kSecAttrService], a[(id)kSecAttrAccount]);
    if (result) *result = NULL;
    return errSecSuccess;
}
static OSStatus KCCopy(CFDictionaryRef query, CFTypeRef *result, OSStatus (^real)(void)) {
    if (gTRKCFrozen) { if (result) *result = NULL; return errSecItemNotFound; }
    OSStatus r = real();
    if (r == errSecSuccess) return r;
    NSDictionary *q = (NSDictionary *)query;
    [gKCLock lock];
    NSMutableArray *hits = [NSMutableArray array];
    for (NSDictionary *it in KCLoad()) if (KCMatches(it, q)) [hits addObject:it];
    [gKCLock unlock];
    if (![hits count]) return r;
    NSLog(@"[TubeReplacer] keychain fallback: SecItemCopyMatching gave %d, answered from the app's copy (%lu item(s), %@)", (int)r, (unsigned long)[hits count], q[(id)kSecAttrService]);
    BOOL wantData = [q[(id)kSecReturnData] boolValue], wantAttrs = [q[(id)kSecReturnAttributes] boolValue];
    BOOL all = [q[(id)kSecMatchLimit] isEqual:(id)kSecMatchLimitAll];
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *it in (all ? hits : @[ hits[0] ])) {
        if (wantAttrs) {
            NSMutableDictionary *d = [NSMutableDictionary dictionaryWithDictionary:it];
            if (!wantData) [d removeObjectForKey:(id)kSecValueData];
            [out addObject:d];
        } else if (wantData) { id v = it[(id)kSecValueData]; if (v) [out addObject:v]; }
        else [out addObject:it];
    }
    if (result) {
        if (!wantData && !wantAttrs) *result = NULL;
        else if (![out count]) return r;
        else *result = all ? (CFTypeRef)[out retain] : (CFTypeRef)[out[0] retain];
    }
    return errSecSuccess;
}
static OSStatus KCUpdate(CFDictionaryRef query, CFDictionaryRef upd, OSStatus (^real)(void)) {
    if (gTRKCFrozen || KCTombed((NSDictionary *)query)) return errSecSuccess;
    OSStatus r = real();
    [gKCLock lock];
    NSMutableArray *items = KCLoad(); BOOL any = NO;
    for (NSMutableDictionary *it in items) if (KCMatches(it, (NSDictionary *)query)) { [it addEntriesFromDictionary:KCOnlyAttrs((NSDictionary *)upd)]; any = YES; }
    if (!any) { // nothing mirrored yet (the item was written before the mirror existed): build it from the query plus the update
        NSMutableDictionary *m = [NSMutableDictionary dictionaryWithDictionary:KCOnlyAttrs((NSDictionary *)query)];
        [m addEntriesFromDictionary:KCOnlyAttrs((NSDictionary *)upd)];
        if (m[(id)kSecValueData]) { [items addObject:m]; any = YES; }
    }
    if (any) KCSave(items);
    [gKCLock unlock];
    return (r != errSecSuccess && any) ? errSecSuccess : r;
}
static OSStatus KCDelete(CFDictionaryRef query, OSStatus (^real)(void)) {
    BOOL removing = TRRemovingNow();
    if (removing) KCTombAdd(KCTombKey((NSDictionary *)query));
    OSStatus r = real();
    NSLog(@"[TubeReplacer] keychain fallback: SecItemDelete -> %d (%@ / %@)", (int)r, ((NSDictionary *)query)[(id)kSecAttrService], ((NSDictionary *)query)[(id)kSecAttrAccount]);
    [gKCLock lock];
    NSMutableArray *items = KCLoad(); NSUInteger before = [items count];
    for (NSInteger i = (NSInteger)[items count] - 1; i >= 0; i--) if (KCMatches(items[i], (NSDictionary *)query)) { if (removing) KCTombAdd(KCTombKey(items[i])); [items removeObjectAtIndex:i]; }
    if ([items count] != before) KCSave(items);
    [gKCLock unlock];
    return (r != errSecSuccess && [items count] != before) ? errSecSuccess : r;
}

static OSStatus tr_add(CFDictionaryRef a, CFTypeRef *r) { return KCAdd(a, r, ^OSStatus{ return orig_add(a, r); }); }
static OSStatus tr_copy(CFDictionaryRef q, CFTypeRef *r) { return KCCopy(q, r, ^OSStatus{ return orig_copy(q, r); }); }
static OSStatus tr_update(CFDictionaryRef q, CFDictionaryRef u) { return KCUpdate(q, u, ^OSStatus{ return orig_update(q, u); }); }
static OSStatus tr_delete(CFDictionaryRef q) { return KCDelete(q, ^OSStatus{ return orig_delete(q); }); }

// Sideloaded (ad-hoc / re-signed, no jailbreak) installs cannot patch C functions, so the hooks above do nothing there.
// The Google apps reach the keychain through four SSOKeychain class methods: hook those too (the Objective-C runtime always works).
static OSStatus (*orig_m_add)(id, SEL, CFDictionaryRef, CFTypeRef *);
static OSStatus (*orig_m_copy)(id, SEL, CFDictionaryRef, CFTypeRef *);
static OSStatus (*orig_m_delete)(id, SEL, CFDictionaryRef);
static OSStatus (*orig_m_update)(id, SEL, CFDictionaryRef, CFDictionaryRef);
static OSStatus m_add(id self_, SEL c, CFDictionaryRef a, CFTypeRef *r) { return KCAdd(a, r, ^OSStatus{ return orig_m_add(self_, c, a, r); }); }
static OSStatus m_copy(id self_, SEL c, CFDictionaryRef q, CFTypeRef *r) { return KCCopy(q, r, ^OSStatus{ return orig_m_copy(self_, c, q, r); }); }
static OSStatus m_delete(id self_, SEL c, CFDictionaryRef q) { return KCDelete(q, ^OSStatus{ return orig_m_delete(self_, c, q); }); }
static OSStatus m_update(id self_, SEL c, CFDictionaryRef q, CFDictionaryRef u) { return KCUpdate(q, u, ^OSStatus{ return orig_m_update(self_, c, q, u); }); }

// Account removal in the app: forget everything the mirror holds, or the copy keeps answering with the removed account.
void TRKeychainMirrorWipe(void) {
    [gKCLock lock];
    NSUInteger n = [KCLoad() count];
    [[NSFileManager defaultManager] removeItemAtPath:KCPath() error:nil];
    [gKCLock unlock];
    NSLog(@"[TubeReplacer] keychain fallback: wiped %lu mirrored item(s)", (unsigned long)n);
}
static void TRHookSSOKeychain(void) {
    static BOOL done = NO;
    if (done) return;
    Class kc = NSClassFromString(@"SSOKeychain");
    if (!kc) return;
    done = YES;
    Class meta = object_getClass(kc);
    SEL sa = NSSelectorFromString(@"secItemAdd:result:"), sc = NSSelectorFromString(@"secItemCopyMatching:result:"),
        sd = NSSelectorFromString(@"secItemDelete:"), su = NSSelectorFromString(@"secItemUpdate:value:");
    int n = 0;
    if (class_getInstanceMethod(meta, sa)) { MSHookMessageEx(meta, sa, (IMP)m_add, (IMP *)&orig_m_add); n++; }
    if (class_getInstanceMethod(meta, sc)) { MSHookMessageEx(meta, sc, (IMP)m_copy, (IMP *)&orig_m_copy); n++; }
    if (class_getInstanceMethod(meta, sd)) { MSHookMessageEx(meta, sd, (IMP)m_delete, (IMP *)&orig_m_delete); n++; }
    if (class_getInstanceMethod(meta, su)) { MSHookMessageEx(meta, su, (IMP)m_update, (IMP *)&orig_m_update); n++; }
    NSLog(@"[TubeReplacer] keychain fallback: hooked %d SSOKeychain class method(s)", n);
}

__attribute__((constructor)) static void TRKeychainFallbackInit(void) {
    gKCLock = [[NSLock alloc] init];
    MSHookFunction((void *)SecItemAdd, (void *)tr_add, (void **)&orig_add);
    MSHookFunction((void *)SecItemCopyMatching, (void *)tr_copy, (void **)&orig_copy);
    MSHookFunction((void *)SecItemUpdate, (void *)tr_update, (void **)&orig_update);
    MSHookFunction((void *)SecItemDelete, (void *)tr_delete, (void **)&orig_delete);
    TRHookSSOKeychain();
    dispatch_async(dispatch_get_main_queue(), ^{ TRHookSSOKeychain(); }); // in case the class was not registered yet
}
