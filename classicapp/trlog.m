#import <Foundation/Foundation.h>
#include <stdarg.h>
#import "trlog.h"

#undef NSLog
#import "../common/TRFileLog.h"
static TRFileLogState *gTRLogState = NULL;
void TRLogf(NSString *format, ...) {
    va_list args; va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    TRSyslogLine(msg);
    @try {
        static TRFileLogState *st = NULL;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ st = TRFileLogSetup(@"TubeReplacer.log", @[@"/var/mobile/Documents", @"/var/mobile", @"/var/tmp"], 300000); });
        static NSString *app = nil;
        if (!app) { app = [([[[NSBundle mainBundle] infoDictionary] objectForKey:@"CFBundleShortVersionString"] ?: @"?") copy]; }
        NSData *line = [[NSString stringWithFormat:@"%@ [%@] %@\n", [NSDate date], app, msg] dataUsingEncoding:NSUTF8StringEncoding];
        TRFileLogAppend(st, line);
        gTRLogState = st;
    } @catch (NSException *e) {}
    [msg release];
}
void TRLogFlushNow(void) { TRFileLogFlushNow(gTRLogState); }
