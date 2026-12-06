// iOS 4.3 has no ARC runtime entry points (they arrived with iOS 5's libobjc) and the toolchain has no
// libarclite, so this ARC-compiled bundle carries its own. They only do the work themselves on iOS 4:
// on iOS 5+ each one hands straight over to libobjc's real function.
#include <objc/runtime.h>
#include <objc/message.h>
#include <Block.h>
#include <dlfcn.h>

typedef id (*TRMsgId)(id, SEL);
typedef void (*TRMsgVoid)(id, SEL);
typedef id (*TRFnId)(id);
typedef void (*TRFnVoid)(id);
typedef void (*TRFnStore)(id *, id);

static void *TRObjC(const char *name) {
    static void *lib = (void *)-1;
    if (lib == (void *)-1) lib = dlopen("/usr/lib/libobjc.A.dylib", RTLD_LAZY | RTLD_NOLOAD);
    return lib ? dlsym(lib, name) : NULL; // NULL on iOS 4: the function does not exist there
}
#define TR_REAL(type, name) static type real = (type)-1; if (real == (type)-1) real = (type)TRObjC(name);

id objc_retain(id o) {
    TR_REAL(TRFnId, "objc_retain")
    if (real) return real(o);
    return o ? ((TRMsgId)objc_msgSend)(o, sel_registerName("retain")) : o;
}
void objc_release(id o) {
    TR_REAL(TRFnVoid, "objc_release")
    if (real) { real(o); return; }
    if (o) ((TRMsgVoid)objc_msgSend)(o, sel_registerName("release"));
}
id objc_autorelease(id o) {
    TR_REAL(TRFnId, "objc_autorelease")
    if (real) return real(o);
    return o ? ((TRMsgId)objc_msgSend)(o, sel_registerName("autorelease")) : o;
}
id objc_autoreleaseReturnValue(id o) {
    TR_REAL(TRFnId, "objc_autoreleaseReturnValue")
    return real ? real(o) : objc_autorelease(o);
}
id objc_retainAutorelease(id o) {
    TR_REAL(TRFnId, "objc_retainAutorelease")
    return real ? real(o) : objc_autorelease(objc_retain(o));
}
id objc_retainAutoreleaseReturnValue(id o) {
    TR_REAL(TRFnId, "objc_retainAutoreleaseReturnValue")
    return real ? real(o) : objc_autorelease(objc_retain(o));
}
id objc_retainAutoreleasedReturnValue(id o) {
    TR_REAL(TRFnId, "objc_retainAutoreleasedReturnValue")
    return real ? real(o) : objc_retain(o);
}
id objc_retainBlock(id b) {
    TR_REAL(TRFnId, "objc_retainBlock")
    if (real) return real(b);
    return b ? (id)_Block_copy((const void *)b) : b;
}
void objc_storeStrong(id *loc, id o) {
    TR_REAL(TRFnStore, "objc_storeStrong")
    if (real) { real(loc, o); return; }
    id old = *loc;
    if (o == old) return;
    *loc = objc_retain(o);
    objc_release(old);
}
