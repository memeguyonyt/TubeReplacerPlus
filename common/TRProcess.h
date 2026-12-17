// TRProcess.h - is this an app the plug-in was meant for?
// The substrate filter plists already limit the plug-ins to their apps; this is a second check for injectors that do
// not honour a filter, so that system daemons and SpringBoard never get the tweak's hooks, timers or network work.
#import <Foundation/Foundation.h>
static inline BOOL TRIsAppProcess(void) {
    static int r = -1;
    if (r < 0) {
        NSBundle *b = [NSBundle mainBundle];
        NSString *bid = [b bundleIdentifier] ?: @"";
        r = ([[b bundlePath] hasSuffix:@".app"] && [bid length] && ![bid hasPrefix:@"com.apple."] ? 1 : 0);
        // the iOS 5 YouTube app is Apple's own
        if (!r && [[bid lowercaseString] rangeOfString:@"youtube"].location != NSNotFound) r = 1;
    }
    return r == 1;
}
