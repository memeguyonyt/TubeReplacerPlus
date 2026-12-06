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

// Crash reports and feedback stay on the device: nothing is sent to anyone's server (not Google's, not the
// tweak author's). The report is saved as a readable text file (plus the raw report) in the app's Documents folder,
// next to TubeReplacer.log, where it can be read or shared by hand.
static NSString *TRCrashDir(void) {
    NSArray *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *base = [docs count] ? docs[0] : NSTemporaryDirectory();
    NSString *dir = [base stringByAppendingPathComponent:@"TubeReplacer crash reports"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}
static id TRCrashGet(id obj, NSString *sel) {
    SEL s = NSSelectorFromString(sel);
    return [obj respondsToSelector:s] ? [obj performSelector:s] : nil;
}

%hook GIPFeedback

+ (void)submitFeedbackWithCollectedData:(GIPFeedbackCollectedData *)collectedData
{
    GIPCrashReportData *crashReport = [collectedData crashReport];
    NSDateFormatter *f = [[[NSDateFormatter alloc] init] autorelease];
    [f setLocale:[[[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"] autorelease]];
    [f setDateFormat:@"yyyy-MM-dd HH-mm-ss"];
    NSString *stamp = [f stringFromDate:[NSDate date]];
    NSString *dir = TRCrashDir();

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
    NSString *txtPath = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"crash %@.txt", stamp]];
    BOOL ok = [txt writeToFile:txtPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    @try {
        NSData *raw = [[collectedData exportAsProto] data];
        if (raw) [raw writeToFile:[dir stringByAppendingPathComponent:[NSString stringWithFormat:@"crash %@.pb", stamp]] atomically:YES];
    } @catch (NSException *e) {}
    NSLog(@"[TubeReplacer] crash report saved on the device (not sent): %@ (%@)", txtPath, ok ? @"ok" : @"could not write");

    [%c(GIPToast) showToast:ok ? @"Report saved on this device (not sent)" : @"Report not sent" forDuration:3.0];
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