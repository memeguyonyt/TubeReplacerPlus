// iOS 4.3 support (YouTube 1.0.1 runs on iOS 4.3).
// Included into every googleapp source with -include (see Makefile), after Foundation/UIKit.
//
// NSJSONSerialization only exists from iOS 5. A weak class reference to it is bound to nil when the
// dylib loads on 4.3, so registering a class later would not help: every use goes through
// TRJSONClass() instead, which is the system class when there is one and our own parser otherwise.
#ifndef TR_IOS4COMPAT_H
#define TR_IOS4COMPAT_H

#ifdef __OBJC__
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#ifdef __cplusplus
extern "C" {
#endif
Class TRJSONClass(void);
#ifdef __cplusplus
}
#endif

#ifndef TR_IOS4COMPAT_IMPL
#define NSJSONSerialization TRJSONClass()
#endif

#endif // __OBJC__
#endif
