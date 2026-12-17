// TRFileLog.h - buffered log file writer shared by the TubeReplacer plug-ins.
//
// The loggers used to open, seek, write and close up to five log files (with a stat and an existence check each) for
// every single line, on whichever thread logged it (mostly the main thread). The tweak logs a lot, so that kept the
// flash storage and the CPU busy and warmed the phone up. Now lines are collected in memory and written in one go on a
// background queue at most twice a second, to file handles opened once.
//
// Include this in exactly one .m file per plug-in; it defines static functions.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <signal.h>
#include <unistd.h>

#define TR_LOG_FLUSH_DELAY 0.5      // seconds a line may wait in memory
#define TR_LOG_FLUSH_BYTES 32768    // write at once when this much is waiting
#define TR_SYSLOG_MAX_CHARS 1500    // the system log copy is cut here (syslogd works hard on long lines)

typedef struct {
    dispatch_queue_t queue;
    NSMutableData *buffer;
    NSMutableArray *handles;        // NSFileHandle, one per writable location
    NSUInteger limit;               // a file starts over when it grows past this
    BOOL scheduled;
} TRFileLogState;

static void TRFileLogFlushLocked(TRFileLogState *s) {
    if (![s->buffer length]) return;
    for (NSFileHandle *fh in s->handles) {
        @try {
            if ([fh offsetInFile] > s->limit) { [fh truncateFileAtOffset:0]; }
            [fh writeData:s->buffer];
        } @catch (NSException *e) {}
    }
    [s->buffer setLength:0];
}

// a crash (bad access, abort ...) must not lose the last half second of lines: the signal handler writes what is in the
// buffer straight to the files (best effort, no locks), then hands the signal on to the app's own crash handler
static TRFileLogState *gTRCrashLog = NULL;
static struct sigaction gTRPrevSig[32];
static void TRFileLogSignal(int sig, siginfo_t *info, void *ctx) {
    TRFileLogState *s = gTRCrashLog;
    if (s && s->buffer) {
        const void *bytes = [s->buffer bytes]; NSUInteger len = [s->buffer length];
        if (bytes && len) for (NSFileHandle *fh in s->handles) { int fd = [fh fileDescriptor]; if (fd >= 0) (void)write(fd, bytes, len); }
        gTRCrashLog = NULL;
    }
    struct sigaction *prev = (sig > 0 && sig < 32) ? &gTRPrevSig[sig] : NULL;
    if (prev && (prev->sa_flags & SA_SIGINFO) && prev->sa_sigaction) { prev->sa_sigaction(sig, info, ctx); return; }
    if (prev && prev->sa_handler != SIG_DFL && prev->sa_handler != SIG_IGN && prev->sa_handler) { prev->sa_handler(sig); return; }
    signal(sig, SIG_DFL); raise(sig);
}
static void TRFileLogInstallCrashFlush(TRFileLogState *s) {
    gTRCrashLog = s;
    int sigs[] = { SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE, SIGTRAP };
    for (unsigned i = 0; i < sizeof(sigs) / sizeof(sigs[0]); i++) {
        struct sigaction sa; memset(&sa, 0, sizeof sa);
        sa.sa_sigaction = TRFileLogSignal; sa.sa_flags = SA_SIGINFO; sigemptyset(&sa.sa_mask);
        sigaction(sigs[i], &sa, &gTRPrevSig[sigs[i]]);
    }
}
static TRFileLogState *TRFileLogSetup(NSString *fileName, NSArray *sharedDirs, NSUInteger limit) {
    TRFileLogState *s = (TRFileLogState *)calloc(1, sizeof(TRFileLogState));
    s->queue = dispatch_queue_create("dev.memeguyonyt.tubereplacer.log", DISPATCH_QUEUE_SERIAL);
    s->buffer = [[NSMutableData alloc] initWithCapacity:TR_LOG_FLUSH_BYTES];
    s->handles = [[NSMutableArray alloc] init];
    s->limit = limit;
    // the app's own Documents folder first (reachable with Filza), then the shared locations the sandbox may allow
    NSMutableArray *paths = [NSMutableArray array];
    NSArray *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    if ([docs count]) [paths addObject:[[docs objectAtIndex:0] stringByAppendingPathComponent:fileName]];
    for (NSString *d in sharedDirs) [paths addObject:[d stringByAppendingPathComponent:fileName]];
    [paths addObject:[NSTemporaryDirectory() stringByAppendingPathComponent:fileName]];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableSet *seen = [NSMutableSet set];
    for (NSString *p in paths) {
        NSString *std = [p stringByStandardizingPath];
        if ([seen containsObject:std]) continue;
        [seen addObject:std];
        if (![fm fileExistsAtPath:p] && ![fm createFileAtPath:p contents:nil attributes:nil]) continue;
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:p];
        if (!fh) continue;
        @try { if ([fh seekToEndOfFile] > limit) [fh truncateFileAtOffset:0]; } @catch (NSException *e) { continue; }
        [s->handles addObject:fh];
    }
    // write what is waiting before the app is suspended or quits
    void (^now)(NSNotification *) = ^(NSNotification *n) { dispatch_sync(s->queue, ^{ TRFileLogFlushLocked(s); }); };
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:now];
    [nc addObserverForName:UIApplicationWillTerminateNotification object:nil queue:nil usingBlock:now];
    TRFileLogInstallCrashFlush(s);
    return s;
}

static void TRFileLogAppend(TRFileLogState *s, NSData *line) {
    if (!s || !line) return;
    [line retain];
    dispatch_async(s->queue, ^{
        [s->buffer appendData:line];
        [line release];
        if ([s->buffer length] >= TR_LOG_FLUSH_BYTES) { TRFileLogFlushLocked(s); return; }
        if (s->scheduled) return;
        s->scheduled = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(TR_LOG_FLUSH_DELAY * NSEC_PER_SEC)), s->queue, ^{
            s->scheduled = NO;
            TRFileLogFlushLocked(s);
        });
    });
}

// write everything now (before a crash handler lets the app die)
static void TRFileLogFlushNow(TRFileLogState *s) {
    if (!s) return;
    dispatch_sync(s->queue, ^{ TRFileLogFlushLocked(s); });
}

// the system log copy: long lines cut short
static void TRSyslogLine(NSString *msg) {
    if ([msg length] > TR_SYSLOG_MAX_CHARS) NSLog(@"%@ …(+%lu)", [msg substringToIndex:TR_SYSLOG_MAX_CHARS], (unsigned long)([msg length] - TR_SYSLOG_MAX_CHARS));
    else NSLog(@"%@", msg);
}
