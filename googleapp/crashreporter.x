#import <Foundation/Foundation.h>
#import "appheaders.h"
#import "common/Protobuf.h"
#import "general.h"
#import <execinfo.h>
#import <mach-o/dyld.h>
#import <objc/message.h>

@interface SomeProtobufClassIDontWantToRE

-(NSData*)data;

@end

@interface GIPFeedbackCollectedData

-(id)crashReport;
-(SomeProtobufClassIDontWantToRE*)exportAsProto;

@end

@interface GIPCrashReportData

-(void)setReportStatus:(int)a1;

@end

@interface GIPFeedback

-(BOOL)hasInternetConnection;

@end


@interface GIPFeedbackLocalizedString

+(id)sendMessageString;
+(id)sendMessageLaterString;

@end

// Crash reports and feedback are never sent to anyone's server (not Google's, not the tweak author's) and no files are
// written for them: the report's summary goes into TubeReplacer.log only.
static id TRCrashGet(id obj, NSString *sel) {
    SEL s = NSSelectorFromString(sel);
    return [obj respondsToSelector:s] ? [obj performSelector:s] : nil;
}

%hook GIPFeedback

+ (void)submitFeedbackWithCollectedData:(GIPFeedbackCollectedData *)collectedData
{
    GIPCrashReportData *crashReport = [collectedData crashReport];

    NSMutableString *txt = [NSMutableString string];
    [txt appendFormat:@"TubeReplacer %@ - YouTube %@ - iOS %@\n", TRPackageVersion(@"dev.memeguyonyt.tubereplacerplus"), version(), [[UIDevice currentDevice] systemVersion]];
    @try {
        if (crashReport) {
            [txt appendFormat:@"Crash date: %@\n", TRCrashGet(crashReport, @"crashDate")];
            NSException *ex = TRCrashGet(crashReport, @"exception");
            if (ex) [txt appendFormat:@"Exception: %@: %@\n", [ex name], [ex reason]];
            if ([(id)crashReport respondsToSelector:@selector(signal)])
                [txt appendFormat:@"Signal: %d\n", ((int (*)(id, SEL))objc_msgSend)(crashReport, @selector(signal))];
            NSArray *stack = TRCrashGet(crashReport, @"callStack");
            if ([stack count]) [txt appendFormat:@"\nCall stack:\n%@\n", [stack componentsJoinedByString:@"\n"]];
            NSArray *logs = TRCrashGet(crashReport, @"logs");
            if ([logs count]) [txt appendFormat:@"\nLogs:\n%@\n", [logs componentsJoinedByString:@"\n"]];
        } else {
            [txt appendString:@"(feedback without a crash report)\n"];
        }
    } @catch (NSException *e) { [txt appendFormat:@"(could not read the report: %@)\n", e]; }
    NSLog(@"[TubeReplacer] crash report (not sent, not saved):\n%@", txt);

    [%c(GIPToast) showToast:@"Report not sent" forDuration:3.0];
    if ([(id)crashReport respondsToSelector:@selector(setReportStatus:)]) [crashReport setReportStatus:1]; // handled: the app stops offering to send it

    [[NSNotificationCenter defaultCenter]
        postNotificationName:@"kGIPFeedbackDidSubmitFeedbackNotification"
                      object:self];
}

%end

// %hook GIPFeedbackCrashReportHandler

// - (id)initWithViewController:(id)controller categoryTag:(id)categoryTag
// {
//     intptr_t slide = _dyld_get_image_vmaddr_slide(0);
//     NSLog(@"ASLR Slide Offset: 0x%lx", (unsigned long)slide);

//     NSLog(@"controller = %@", controller);
//     NSLog(@"controller class = %@", [controller class]);

//     void *callstack[128];
//     int frames = backtrace(callstack, 128);
//     char **symbols = backtrace_symbols(callstack, frames);

//     NSMutableString *callstackString =
//         [NSMutableString stringWithString:@"uwu >_<"];

//     for (int i = 0; i < frames; i++)
//         [callstackString appendFormat:@"%s\n", symbols[i]];

//     free(symbols);

//     NSLog(@"%@", callstackString);

//     return %orig(controller, categoryTag);
// }

// - (void)alertView:(id)alertView clickedButtonAtIndex:(int)clickedButtonIndex
// {
//     NSLog(@"alert aaaaaaa");
//     NSLog(@"view controller -> %@", [self valueForKey:@"viewController_"]);

//     %orig(alertView, clickedButtonIndex);
// }

// %end