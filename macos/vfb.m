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
#include <signal.h>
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

// Held for the life of the process: releasing it removes the display.
static CGVirtualDisplay *g_display;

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
            exit(3);
        };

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

        // Report the display once WindowServer has it online in our mode.
        CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + READY_TIMEOUT_S;
        __block dispatch_source_t poll = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                                dispatch_get_main_queue());
        dispatch_source_set_timer(poll, DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC, 10 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(poll, ^{
            if (display_ready(did, width, height)) {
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
                int fd = displayfd >= 0 ? displayfd : STDOUT_FILENO;
                if (write(fd, line, (size_t)n) != n) die("could not write the display number");
                if (displayfd >= 0 && displayfd != STDOUT_FILENO) close(displayfd);
            } else if (CFAbsoluteTimeGetCurrent() > deadline) {
                CGDisplayModeRef m = CGDisplayCopyDisplayMode(did);
                die("display %u not ready in %.0fs (online=%d mode=%zux%zu px=%zux%zu, want %ux%u)",
                    did, READY_TIMEOUT_S, CGDisplayIsOnline(did),
                    m ? CGDisplayModeGetWidth(m) : 0, m ? CGDisplayModeGetHeight(m) : 0,
                    m ? CGDisplayModeGetPixelWidth(m) : 0, m ? CGDisplayModeGetPixelHeight(m) : 0,
                    width, height);
            }
        });
        dispatch_resume(poll);

        dispatch_main();
    }
}
