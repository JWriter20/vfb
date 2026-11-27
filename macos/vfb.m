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
#include <errno.h>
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
#define PLACEHOLDER_S 4.0  // how long to leave a 1x1 placeholder mode before switching
#define RESWITCH_S 3.0     // how long a switch may take before it is made again
#define MAX_SWITCHES 4
#define REMOVE_TIMEOUT_S 10.0

// Held for the life of the process: releasing it removes the display.
static CGVirtualDisplay *g_display;
static CGDirectDisplayID g_did;
static int g_lockfd = -1;

// The per-user temporary directory, the same for every process of the user
// whatever its environment (a LaunchAgent, ssh, a terminal).
static void user_tmp_path(char *out, size_t size, const char *name) {
    char dir[1024];
    if (!confstr(_CS_DARWIN_USER_TEMP_DIR, dir, sizeof dir)) snprintf(dir, sizeof dir, "/tmp/");
    snprintf(out, size, "%s%svfb-%u-%s", dir, dir[strlen(dir) - 1] == '/' ? "" : "/", getuid(), name);
}

// ColorSync registers every display identity (vendor, product, serial) it
// sees as a device and keeps it for good, and it re-reads that registry on
// every display change. A new serial per run grew it by one device a run: 84
// stale devices on 2026-11-27, where every change kept colorsync busy. So the
// serial comes from a slot: the lowest one no running vfb holds, which keeps
// the registry at one device per vfb that ever ran at the same time.
static void die(const char *fmt, ...) __attribute__((noreturn, format(printf, 1, 2)));

// Objects that live as long as the process. Held here, not just retained, so
// they stay reachable and `leaks` (tests/smoke.py) reports none.
static dispatch_source_t g_sources[8];
static void keep(dispatch_source_t s) {
    for (int i = 0; i < 8; i++)
        if (!g_sources[i]) { g_sources[i] = s; return; }
    die("too many dispatch sources");
}
static id g_settings;

#define SLOTS 256
static unsigned claim_slot(void) {
    for (unsigned k = 0; k < SLOTS; k++) {
        char path[1200], name[32];
        snprintf(name, sizeof name, "slot%u.lock", k);
        user_tmp_path(path, sizeof path, name);
        int fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
        if (fd < 0) die("cannot open %s: %s", path, strerror(errno));
        if (flock(fd, LOCK_EX | LOCK_NB) == 0) return k;  // fd stays open: held until exit
        close(fd);
    }
    // A one-off identity would add a ColorSync device that only root can
    // remove, so a full house is an error, not a fallback.
    die("all %u displays are in use (one vfb per display)", SLOTS);
}

static double now_s(void) { return CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970; }

// Take the change lock, then wait out the gap since the last change, which
// the lock file holds as a timestamp. A vfb that was SIGKILLed never writes
// its removal time, so the gap after it is measured from its creation.
static void change_begin(void) {
    if (g_lockfd < 0) {
        char path[1200];
        user_tmp_path(path, sizeof path, "change.lock");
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

// Is the display still in WindowServer's online list?
static BOOL still_online(CGDirectDisplayID id) {
    CGDirectDisplayID ids[64];
    uint32_t n = 0;
    if (CGGetOnlineDisplayList(64, ids, &n) != kCGErrorSuccess) return NO;
    for (uint32_t i = 0; i < n; i++) if (ids[i] == id) return YES;
    return NO;
}

// Remove the display on the way out and wait until WindowServer has taken
// it off its online list, holding the change lock so the next vfb waits for
// it. This runs inside exit(), often from a main-queue handler, where no run
// loop callback can be delivered, so it polls.
static void remove_display(void) {
    if (!g_display) return;
    change_begin();
    g_display = nil;  // the last reference: this removes the display
    for (double end = now_s() + REMOVE_TIMEOUT_S; still_online(g_did) && now_s() < end;)
        usleep(50 * 1000);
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

// Is the display online and in the mode we asked for: the size in points,
// backed by scale x the pixels (a 1x mode of the same size does not count)?
static BOOL display_ready(CGDirectDisplayID id, unsigned w, unsigned h, unsigned scale) {
    if (!CGDisplayIsOnline(id)) return NO;
    CGDisplayModeRef m = CGDisplayCopyDisplayMode(id);
    if (!m) return NO;
    BOOL ok = CGDisplayModeGetWidth(m) == w && CGDisplayModeGetHeight(m) == h &&
              CGDisplayModeGetPixelWidth(m) == w * scale;
    CGDisplayModeRelease(m);
    return ok;
}

// WindowServer remembers the mode a display identity last had and brings it
// back in that mode, and vfb's identities are reused (see claim_slot). Switch
// it to the mode asked for, saved as that identity's default so a run at the
// same size next time needs no switch. Returns whether a switch was made.
// VFB_DEBUG=1 traces how the display comes up, on stderr.
static double g_t0;
static BOOL g_debug;
static void trace(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void trace(const char *fmt, ...) {
    if (!g_debug) return;
    va_list ap;
    va_start(ap, fmt);
    fprintf(stderr, "vfb %7.3f ", CFAbsoluteTimeGetCurrent() - g_t0);
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    va_end(ap);
}

static BOOL switch_mode(CGDirectDisplayID id, unsigned w, unsigned h, unsigned scale) {
    CFDictionaryRef opts = (__bridge CFDictionaryRef)
        @{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes: @YES};
    CFArrayRef modes = CGDisplayCopyAllDisplayModes(id, opts);
    if (!modes) return NO;
    CGDisplayModeRef pick = NULL;
    for (CFIndex i = 0; i < CFArrayGetCount(modes) && !pick; i++) {
        CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
        if (CGDisplayModeGetWidth(m) == w && CGDisplayModeGetHeight(m) == h &&
            CGDisplayModeGetPixelWidth(m) == w * scale)
            pick = m;
    }
    BOOL ok = NO;
    CGDisplayConfigRef cfg;
    CGError err = kCGErrorFailure;
    if (pick && CGBeginDisplayConfiguration(&cfg) == kCGErrorSuccess) {
        CGConfigureDisplayWithDisplayMode(cfg, id, pick, NULL);
        err = CGCompleteDisplayConfiguration(cfg, kCGConfigurePermanently);
        ok = err == kCGErrorSuccess;
    }
    trace("switch to %ux%u@%u: %ld modes, %s, %s (%d)", w, h, scale, (long)CFArrayGetCount(modes),
          pick ? "found" : "no such mode", ok ? "ok" : "failed", err);
    CFRelease(modes);
    return ok;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        g_t0 = CFAbsoluteTimeGetCurrent();
        g_debug = getenv("VFB_DEBUG") && *getenv("VFB_DEBUG") && strcmp(getenv("VFB_DEBUG"), "0");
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
        desc.serialNum = 0x56460000u + claim_slot();  // 'VF' + slot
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
        g_settings = settings;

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
            keep(s);
        }

        // Exit with the parent, like Xvfb under setpriv --pdeathsig.
        if (parentwatch) {
            pid_t ppid = getppid();
            if (ppid <= 1) exit(0);
            dispatch_source_t p = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, ppid,
                                                         DISPATCH_PROC_EXIT, dispatch_get_main_queue());
            dispatch_source_set_event_handler(p, ^{ exit(0); });
            dispatch_resume(p);
            keep(p);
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
            keep(in);
        }

        // Report the display once WindowServer has it online in our mode.
        CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + READY_TIMEOUT_S;
        __block dispatch_source_t poll = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                                dispatch_get_main_queue());
        // On Intel VMs a reused identity can come online in a 1x1 placeholder
        // mode that never clears by itself. A switch made in its first ~0.5 s
        // reports success and is lost (23/25 rounds); one made after
        // PLACEHOLDER_S takes (50/50). So wait for a real mode or that long,
        // and switch again if a switch has not taken.
        __block int switches = 0;
        __block CFAbsoluteTime online_at = 0, switched_at = 0;
        static char last[96];  // the last traced state
        dispatch_source_set_event_handler(poll, ^{
            if (g_debug) {
                char now[96];
                CGDisplayModeRef dm = CGDisplayCopyDisplayMode(did);
                snprintf(now, sizeof now, "online=%d mode=%zux%zu px=%zux%zu", CGDisplayIsOnline(did),
                         dm ? CGDisplayModeGetWidth(dm) : 0, dm ? CGDisplayModeGetHeight(dm) : 0,
                         dm ? CGDisplayModeGetPixelWidth(dm) : 0, dm ? CGDisplayModeGetPixelHeight(dm) : 0);
                if (dm) CGDisplayModeRelease(dm);
                if (strcmp(now, last)) trace("%s", strcpy(last, now));
            }
            CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
            if (CGDisplayIsOnline(did) && !display_ready(did, width, height, scale)) {
                CGDisplayModeRef m = CGDisplayCopyDisplayMode(did);
                if (m) {  // online in some other mode: the identity's last one
                    BOOL placeholder = CGDisplayModeGetPixelWidth(m) <= 1;
                    CGDisplayModeRelease(m);
                    if (!online_at) online_at = t;
                    if ((!placeholder || t - online_at > PLACEHOLDER_S) &&
                        (!switches || t - switched_at > RESWITCH_S) && switches < MAX_SWITCHES) {
                        switch_mode(did, width, height, scale);
                        switches++;
                        switched_at = CFAbsoluteTimeGetCurrent();
                    }
                }
            }
            if (display_ready(did, width, height, scale)) {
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
                dispatch_source_cancel(poll);
                CGDisplayModeRef m = CGDisplayCopyDisplayMode(did);
                die("display %u not ready in %.0fs (online=%d mode=%zux%zu px=%zux%zu, want %ux%u px=%ux%u, %d switches)",
                    did, READY_TIMEOUT_S, CGDisplayIsOnline(did),
                    m ? CGDisplayModeGetWidth(m) : 0, m ? CGDisplayModeGetHeight(m) : 0,
                    m ? CGDisplayModeGetPixelWidth(m) : 0, m ? CGDisplayModeGetPixelHeight(m) : 0,
                    width, height, width * scale, height * scale, switches);
            }
        });
        dispatch_source_set_timer(poll, DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC, 20 * NSEC_PER_MSEC);
        dispatch_resume(poll);

        dispatch_main();
    }
}
