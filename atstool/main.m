// trc-ats: allow plain http (App Transport Security) in ProTube 2. The system media player loads the video from the
// local stream server over http and reads the exception from the app's Info.plist on disk, so it has to be written there (run by postinst as root).
#import <Foundation/Foundation.h>

int main(int argc, char **argv) {
    @autoreleasepool {
        NSSet *ids = [NSSet setWithObject:@"de.j-gessner.protube2"];   // only ProTube 2
        NSFileManager *fm = [NSFileManager defaultManager];
        int patched = 0;
        for (NSString *root in @[ @"/var/containers/Bundle/Application", @"/private/var/containers/Bundle/Application", @"/var/mobile/Containers/Bundle/Application", @"/var/mobile/Applications", @"/Applications" ]) {
            NSMutableArray *apps = [NSMutableArray array];
            for (NSString *a in [fm contentsOfDirectoryAtPath:root error:nil]) {
                if ([a hasSuffix:@".app"]) [apps addObject:[root stringByAppendingPathComponent:a]];
                else for (NSString *b in [fm contentsOfDirectoryAtPath:[root stringByAppendingPathComponent:a] error:nil])
                    if ([b hasSuffix:@".app"]) [apps addObject:[[root stringByAppendingPathComponent:a] stringByAppendingPathComponent:b]];
            }
            for (NSString *app in apps) {
                NSString *p = [app stringByAppendingPathComponent:@"Info.plist"];
                NSMutableDictionary *d = [NSMutableDictionary dictionaryWithContentsOfFile:p];
                if (![ids containsObject:d[@"CFBundleIdentifier"]]) continue;
                NSDictionary *ats = d[@"NSAppTransportSecurity"];
                if ([ats[@"NSAllowsArbitraryLoads"] boolValue] && [ats[@"NSAllowsArbitraryLoadsForMedia"] boolValue]) continue;
                d[@"NSAppTransportSecurity"] = @{ @"NSAllowsArbitraryLoads": @YES, @"NSAllowsArbitraryLoadsInWebContent": @YES, @"NSAllowsArbitraryLoadsForMedia": @YES };
                NSData *out = [NSPropertyListSerialization dataWithPropertyList:d format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
                BOOL ok = out && [out writeToFile:p atomically:YES];
                printf("%s: %s\n", [d[@"CFBundleIdentifier"] UTF8String], ok ? "ATS exception written" : "failed");
                if (ok) { patched++; [fm setAttributes:@{ NSFilePosixPermissions: @0644 } ofItemAtPath:p error:nil]; }
            }
        }
        printf("trc-ats: %d app(s) patched\n", patched);
    }
    return 0;
}
