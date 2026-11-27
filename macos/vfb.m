// vfb for macOS: an Xvfb-compatible front end to a CGVirtualDisplay.
//
// The display is a real WindowServer display, composited on the GPU, so a
// window on it renders exactly as on a physical panel with the same mode.
// It exists for as long as this process runs.
//
//   vfb [:N] [-displayfd FD] [-screen 0 WxH[xD]] [-scale 1|2] [-refresh HZ]
//       [-gamut p3|srgb] [-name NAME] [-report geometry] [-eofexit]
//       [-noparentwatch] [Xvfb flags, ignored]
//
// The "display number" this tool reports (on -displayfd, or stdout without
// it) is the CGDirectDisplayID, which is also NSScreen's NSScreenNumber, so a
// client given DISPLAY=:<id> can find the screen. With -report geometry the
// line is "N X Y W H SCALE": the display's frame on the desktop in points
// (top-left origin, as CGDisplayBounds gives it) and its backing scale.

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/file.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// Private CoreGraphics API. Checked against the live classes with the ObjC
// runtime on macOS 27: mode width/height are 32-bit, not NSUInteger.
@class CGVirtualDisplay;

@interface CGVirtualDisplayDescriptor : NSObject
@property(retain, nonatomic) dispatch_queue_t queue;
@property(retain, nonatomic) NSString *name;
@property(nonatomic) unsigned int maxPixelsHigh;
@property(nonatomic) unsigned int maxPixelsWide;
@property(nonatomic) CGSize sizeInMillimeters;
@property(nonatomic) unsigned int serialNum;
@property(nonatomic) unsigned int productID;
@property(nonatomic) unsigned int vendorID;
@property(nonatomic) CGPoint redPrimary;
@property(nonatomic) CGPoint greenPrimary;
@property(nonatomic) CGPoint bluePrimary;
@property(nonatomic) CGPoint whitePoint;
@property(copy, nonatomic) void (^terminationHandler)(id, CGVirtualDisplay *);
@end

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width
                       height:(unsigned int)height
                  refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property(retain, nonatomic) NSArray *modes;
@property(nonatomic) unsigned int hiDPI;
@end

@interface CGVirtualDisplay : NSObject
@property(readonly, nonatomic) CGDirectDisplayID displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

#define READY_TIMEOUT_S 15.0
// Every display change makes WindowServer re-lay out each app's windows and
// colorsync rebuild every display's profile. Changes that arrive faster than
// that settles pile up: on 2026-11-26, 30 back-to-back create/remove cycles
// left colorsync.displayservices answering display-info requests at ~12/s for
// ten hours, every display query took 30-75 s, and WindowServer finally
// exited and logged the session out. So vfb makes one change at a time, per
// user, and leaves a gap after each.
#define SETTLE_S 2.0
#define REMOVE_TIMEOUT_S 10.0

// Held for the life of the process: releasing it removes the display.
static CGVirtualDisplay *g_display;
static CGDirectDisplayID g_did;
static volatile BOOL g_removed;  // set by the reconfiguration callback
static int g_lockfd = -1;
static BOOL g_waiting;      // still waiting for the display to come up
static void (^g_check)(void);  // runs the readiness check

static double now_s(void) { return CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970; }

// Take the change lock, then wait out the gap since the last change, which
// the lock file holds as a timestamp. A vfb that was SIGKILLed never writes
// its removal time, so the gap after it is measured from its creation.
static void change_begin(void) {
    if (g_lockfd < 0) {
        const char *tmp = getenv("TMPDIR");
        char path[1024];
        snprintf(path, sizeof path, "%s/vfb-%u.lock", tmp && *tmp ? tmp : "/tmp", getuid());
        g_lockfd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
        if (g_lockfd < 0) return;  // no lock dir: carry on unserialised
    }
    while (flock(g_lockfd, LOCK_EX) < 0) {}
    char buf[64] = {0};
    double last = pread(g_lockfd, buf, sizeof buf - 1, 0) > 0 ? atof(buf) : 0;
    double wait = last + SETTLE_S - now_s();
    if (wait > SETTLE_S) wait = SETTLE_S;  // clock went backwards
    if (wait > 0) usleep((useconds_t)(wait * 1e6));
}

static void change_end(void) {
    if (g_lockfd < 0) return;
    char buf[64];
    int n = snprintf(buf, sizeof buf, "%.3f\n", now_s());
    if (ftruncate(g_lockfd, 0) == 0 && pwrite(g_lockfd, buf, (size_t)n, 0) != n) {}
    flock(g_lockfd, LOCK_UN);
}

static void reconfigured(CGDirectDisplayID id, CGDisplayChangeSummaryFlags flags, void *_u) {
    if (id != g_did || (flags & kCGDisplayBeginConfigurationFlag)) return;
    if (flags & kCGDisplayRemoveFlag) g_removed = YES;
    else if (g_waiting && g_check) g_check();
}

// Remove the display on the way out and wait until WindowServer says it is
// gone, holding the change lock so the next vfb waits for it.
static void remove_display(void) {
    if (!g_display) return;
    change_begin();
    g_display = nil;  // the last reference: this removes the display
    for (double end = now_s() + REMOVE_TIMEOUT_S; !g_removed && now_s() < end;)
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
    change_end();
}

static void die(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    fputs("vfb: ", stderr);
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    va_end(ap);
    exit(1);
}

static void usage(void) {
    fputs("usage: vfb [:N] [-displayfd FD] [-screen 0 WxH[xD]] [-scale 1|2]\n"
          "           [-refresh HZ] [-gamut p3|srgb] [-name NAME] [-report geometry]\n"
          "           [-eofexit] [-noparentwatch]\n",
          stderr);
    exit(2);
}

// Xvfb flags we accept and ignore, with how many values each takes, so an
// Xvfb command line works unchanged.
static int ignored_arity(const char *a) {
    static const char *zero[] = {"-ac", "-nocursor", "-br", "-wr", "-noreset",
                                 "-nolock", "-terminate", "-quiet", NULL};
    static const char *one[] = {"-nolisten", "-listen", "-extension", "+extension",
                                "-fp", "-dpi", "-fbdir", "-shmem", "-auth",
                                "-pixdepths", "-depth", "-cc", "-fakescreenfps", NULL};
    for (int i = 0; zero[i]; i++) if (!strcmp(a, zero[i])) return 0;
    for (int i = 0; one[i]; i++) if (!strcmp(a, one[i])) return 1;
    return -1;
}

// Is the display online and in the mode we asked for (in points)?
static BOOL display_ready(CGDirectDisplayID id, unsigned w, unsigned h) {
    if (!CGDisplayIsOnline(id)) return NO;
    CGDisplayModeRef m = CGDisplayCopyDisplayMode(id);
    if (!m) return NO;
    BOOL ok = CGDisplayModeGetWidth(m) == w && CGDisplayModeGetHeight(m) == h;
    CGDisplayModeRelease(m);
    return ok;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        int displayfd = -1;
        unsigned width = 1920, height = 1080, scale = 1;
        double refresh = 60.0;
        BOOL p3 = YES, parentwatch = YES, geometry = NO, eofexit = NO;
        NSString *name = @"Virtual Display";

        for (int i = 1; i < argc; i++) {
            const char *a = argv[i];
#define NEXT() (i + 1 < argc ? argv[++i] : (usage(), (char *)NULL))
            if (a[0] == ':') {
                // Xvfb's display number. Ours is the CGDirectDisplayID the
                // system assigns, so a requested number is ignored.
            } else if (!strcmp(a, "-displayfd")) {
                displayfd = atoi(NEXT());
            } else if (!strcmp(a, "-screen")) {
                NEXT();  // screen index; only screen 0 exists
                const char *g = NEXT();
                unsigned depth = 0;
                if (sscanf(g, "%ux%ux%u", &width, &height, &depth) < 2 || !width || !height)
                    die("bad -screen geometry '%s' (want WxH or WxHxD)", g);
            } else if (!strcmp(a, "-scale")) {
                scale = (unsigned)atoi(NEXT());
                if (scale != 1 && scale != 2) die("-scale must be 1 or 2");
            } else if (!strcmp(a, "-refresh")) {
                refresh = atof(NEXT());
                if (refresh <= 0) die("-refresh must be positive");
            } else if (!strcmp(a, "-gamut")) {
                const char *g = NEXT();
                if (!strcmp(g, "p3")) p3 = YES;
                else if (!strcmp(g, "srgb")) p3 = NO;
                else die("-gamut must be p3 or srgb");
            } else if (!strcmp(a, "-name")) {
                name = [NSString stringWithUTF8String:NEXT()];
            } else if (!strcmp(a, "-report")) {
                const char *r = NEXT();
                if (strcmp(r, "geometry")) die("-report takes 'geometry'");
                geometry = YES;
            } else if (!strcmp(a, "-eofexit")) {
                eofexit = YES;
            } else if (!strcmp(a, "-noparentwatch")) {
                parentwatch = NO;
            } else if (!strcmp(a, "-h") || !strcmp(a, "-help") || !strcmp(a, "--help")) {
                usage();
            } else {
                int n = ignored_arity(a);
                if (n < 0) die("unknown option '%s'", a);
                while (n-- > 0) NEXT();
            }
#undef NEXT
        }

        unsigned pxw = width * scale, pxh = height * scale;
        // Pixel density of current Apple panels: ~218 ppi Retina, ~109 at 1x.
        double ppi = scale == 2 ? 218.0 : 109.0;

        CGVirtualDisplayDescriptor *desc = [[CGVirtualDisplayDescriptor alloc] init];
        desc.queue = dispatch_get_main_queue();
        desc.name = name;
        desc.maxPixelsWide = pxw;
        desc.maxPixelsHigh = pxh;
        desc.sizeInMillimeters = CGSizeMake(pxw / ppi * 25.4, pxh / ppi * 25.4);
        desc.vendorID = 0x1234;
        desc.productID = 0x5678;
        desc.serialNum = (unsigned)getpid();
        if (p3) {  // Display P3, D65 white: what Apple's own panels report
            desc.redPrimary = CGPointMake(0.680, 0.320);
            desc.greenPrimary = CGPointMake(0.265, 0.690);
            desc.bluePrimary = CGPointMake(0.150, 0.060);
        } else {  // sRGB / Rec.709
            desc.redPrimary = CGPointMake(0.640, 0.330);
            desc.greenPrimary = CGPointMake(0.300, 0.600);
            desc.bluePrimary = CGPointMake(0.150, 0.060);
        }
        desc.whitePoint = CGPointMake(0.3127, 0.3290);
        desc.terminationHandler = ^(id _a, CGVirtualDisplay *_d) {
            fputs("vfb: the system removed the virtual display\n", stderr);
            g_removed = YES;
            exit(3);
        };

        CGDisplayRegisterReconfigurationCallback(reconfigured, NULL);
        change_begin();  // released once the display is up, or at exit
        CGVirtualDisplay *display = [[CGVirtualDisplay alloc] initWithDescriptor:desc];
        if (!display || !display.displayID)
            die("could not create a virtual display (no GUI session? run inside the "
                "logged-in user's session, e.g. from a LaunchAgent)");

        CGVirtualDisplaySettings *settings = [[CGVirtualDisplaySettings alloc] init];
        settings.hiDPI = scale == 2 ? 1 : 0;
        NSMutableArray *modes = [NSMutableArray array];
        [modes addObject:[[CGVirtualDisplayMode alloc] initWithWidth:width
                                                              height:height
                                                         refreshRate:refresh]];
        settings.modes = modes;
        if (![display applySettings:settings]) die("applySettings failed");

        g_display = display;
        CGDirectDisplayID did = display.displayID;
        g_did = did;
        display = nil;  // g_display holds the only reference
        atexit(remove_display);

        // Stop on SIGTERM/SIGINT/SIGHUP; exiting removes the display.
        int sigs[] = {SIGTERM, SIGINT, SIGHUP};
        for (int i = 0; i < 3; i++) {
            signal(sigs[i], SIG_IGN);
            dispatch_source_t s = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL,
                                                         sigs[i], 0, dispatch_get_main_queue());
            dispatch_source_set_event_handler(s, ^{ exit(0); });
            dispatch_resume(s);
            (void)CFBridgingRetain(s);
        }

        // Exit with the parent, like Xvfb under setpriv --pdeathsig.
        if (parentwatch) {
            pid_t ppid = getppid();
            if (ppid <= 1) exit(0);
            dispatch_source_t p = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, ppid,
                                                         DISPATCH_PROC_EXIT, dispatch_get_main_queue());
            dispatch_source_set_event_handler(p, ^{ exit(0); });
            dispatch_resume(p);
            (void)CFBridgingRetain(p);
            if (getppid() != ppid) exit(0);  // parent died before the watch began
        }

        // Exit when stdin closes: a graceful stop that works where signals don't.
        if (eofexit) {
            dispatch_source_t in = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, STDIN_FILENO, 0,
                                                          dispatch_get_main_queue());
            dispatch_source_set_event_handler(in, ^{
                char buf[256];
                if (read(STDIN_FILENO, buf, sizeof buf) <= 0) exit(0);
            });
            dispatch_resume(in);
            (void)CFBridgingRetain(in);
        }

        // Report the display once WindowServer has it online in our mode. The
        // check runs when WindowServer says our display changed, and on a slow
        // timer in case that notice never comes, not on a tight poll: every
        // query is a round trip to WindowServer while it is reconfiguring.
        CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + READY_TIMEOUT_S;
        g_waiting = YES;
        __block dispatch_source_t poll = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                                dispatch_get_main_queue());
        g_check = ^{
            if (!g_waiting) return;
            if (display_ready(did, width, height)) {
                g_waiting = NO;
                dispatch_source_cancel(poll);
                char line[128];
                int n;
                if (geometry) {
                    CGRect b = CGDisplayBounds(did);
                    n = snprintf(line, sizeof line, "%u %.0f %.0f %.0f %.0f %u\n", did,
                                 b.origin.x, b.origin.y, b.size.width, b.size.height, scale);
                } else {
                    n = snprintf(line, sizeof line, "%u\n", did);
                }
                change_end();  // up: the next vfb may start its change
                int fd = displayfd >= 0 ? displayfd : STDOUT_FILENO;
                if (write(fd, line, (size_t)n) != n) die("could not write the display number");
                if (displayfd >= 0 && displayfd != STDOUT_FILENO) close(displayfd);
            } else if (CFAbsoluteTimeGetCurrent() > deadline) {
                g_waiting = NO;
                CGDisplayModeRef m = CGDisplayCopyDisplayMode(did);
                die("display %u not ready in %.0fs (online=%d mode=%zux%zu px=%zux%zu, want %ux%u)",
                    did, READY_TIMEOUT_S, CGDisplayIsOnline(did),
                    m ? CGDisplayModeGetWidth(m) : 0, m ? CGDisplayModeGetHeight(m) : 0,
                    m ? CGDisplayModeGetPixelWidth(m) : 0, m ? CGDisplayModeGetPixelHeight(m) : 0,
                    width, height);
            }
        };
        dispatch_source_set_timer(poll, DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC, 100 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(poll, ^{ g_check(); });
        dispatch_resume(poll);

        // The reconfiguration callback is delivered on the main run loop, so
        // run that (it also drains the main dispatch queue).
        CFRunLoopRun();
        return 0;
    }
}
