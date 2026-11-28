// vfb for macOS: an Xvfb-compatible front end to CGVirtualDisplay.
//
// Each screen is a real WindowServer display, composited on the GPU, so a
// window on it renders exactly as on a physical panel with the same mode.
// The displays exist for as long as this process runs; any number of vfb
// processes run at once, each with its own sizes and scales.
//
//   vfb [:N] [-screen S WxH[xD]]... [-scale 1|2] [-dpi PPI] [-refresh HZ]
//       [-gamut p3|srgb] [-name NAME] [-displayfd FD] [-report geometry]
//       [-eofexit] [-noparentwatch] [any other Xvfb option, accepted and ignored]
//
// The "display number" this tool reports (on -displayfd, or stdout without
// it) is the CGDirectDisplayID, which is also NSScreen's NSScreenNumber, so a
// client given DISPLAY=:<id> can find the screen; vfb prints one per screen
// on one line. With -report geometry it prints a line per screen,
// "N X Y W H SCALE": the display's frame on the desktop in points (top-left
// origin, as CGDisplayBounds gives it) and its backing scale.
//
// -dpi is the panel's pixel density (it sets the display's physical size;
// Apple panels are ~218 at 2x and ~109 at 1x, the defaults). -fakescreenfps
// is -refresh. The depth in -screen is 24 or 30. Virtual displays always
// scan out 8 bits per channel; 30 makes an HDR display instead (an HDR
// transfer function, so macOS gives it extended dynamic range), which is
// what browsers report as 30 on a Mac: Chrome gives screen.colorDepth 30
// only on an HDR display, and matches (dynamic-range: high) there; Firefox
// gives 30 on either. Apple silicon makes the HDR display; the Intel Mac
// tested did not, and vfb then exits rather than report 24. :N is ignored: macOS assigns the
// display IDs. -I ignores the rest of the command line, as in Xvfb.

#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#include <errno.h>
#include <mach-o/dyld.h>
#include <spawn.h>
#include <sys/wait.h>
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
// transferFunction 1 is HDR (EDR headroom); 0 is SDR, as the plain init.
- (instancetype)initWithWidth:(unsigned int)width
                       height:(unsigned int)height
                  refreshRate:(double)refreshRate
             transferFunction:(unsigned int)transferFunction;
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
#define SETTLED_S 1.0      // several screens: how long all must hold their modes before the report
#define REMOVE_TIMEOUT_S 10.0

// One per -screen. disp is held for the life of the process: releasing it
// removes the display.
#define MAX_SCREENS 16
typedef struct {
    unsigned n, w, h, depth;
    __strong CGVirtualDisplay *disp;
    __strong id settings;
    CGDirectDisplayID did;
    int switches;
    BOOL up;  // reported; from then on the mode is only kept
    CFAbsoluteTime online_at, switched_at, deadline;
} vscreen;
static vscreen g_scr[MAX_SCREENS];
static int g_nscr;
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
static dispatch_source_t g_sources[8 + MAX_SCREENS];
static void keep(dispatch_source_t s) {
    for (int i = 0; i < 8 + MAX_SCREENS; i++)
        if (!g_sources[i]) { g_sources[i] = s; return; }
    die("too many dispatch sources");
}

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

// Remove the displays on the way out, last first, and wait until
// WindowServer has taken each off its online list, holding the change lock
// so the next vfb waits for it. This runs inside exit(), often from a
// main-queue handler, where no run loop callback can be delivered, so it
// polls.
static void remove_display(void) {
    for (int k = g_nscr - 1; k >= 0; k--) {
        vscreen *v = &g_scr[k];
        if (!v->disp) continue;
        change_begin();
        v->disp = nil;  // the last reference: this removes the display
        v->settings = nil;
        for (double end = now_s() + REMOVE_TIMEOUT_S; still_online(v->did) && now_s() < end;)
            usleep(50 * 1000);
        change_end();
    }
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
    fputs("usage: vfb [:N] [-screen S WxH[xD]]... [-scale 1|2] [-dpi PPI] [-refresh HZ]\n"
          "           [-gamut p3|srgb] [-name NAME] [-displayfd FD] [-report geometry]\n"
          "           [-eofexit] [-noparentwatch] [other Xvfb options, accepted and ignored]\n",
          stderr);
    exit(2);
}

// Xvfb's command line, generated from xvfbopts.go (tests/xvfbopts.py checks
// they match): n values always, then up to opt more while the next argument
// is not an option (and, if numeric, is a number).
static const struct { const char *name; int n, opt, numeric; } xopts[] = {
    {"-ac", 0, 0, 0},
    {"-br", 0, 0, 0},
    {"-wr", 0, 0, 0},
    {"+bs", 0, 0, 0},
    {"-bs", 0, 0, 0},
    {"-c", 0, 0, 0},
    {"-r", 0, 0, 0},
    {"r", 0, 0, 0},
    {"+byteswappedclients", 0, 0, 0},
    {"-byteswappedclients", 0, 0, 0},
    {"-nocursor", 0, 0, 0},
    {"-core", 0, 0, 0},
    {"-dpms", 0, 0, 0},
    {"+iglx", 0, 0, 0},
    {"-iglx", 0, 0, 0},
    {"-nolock", 0, 0, 0},
    {"-noreset", 0, 0, 0},
    {"-reset", 0, 0, 0},
    {"-pn", 0, 0, 0},
    {"-nopn", 0, 0, 0},
    {"-retro", 0, 0, 0},
    {"-tst", 0, 0, 0},
    {"v", 0, 0, 0},
    {"-v", 0, 0, 0},
    {"+xinerama", 0, 0, 0},
    {"-xinerama", 0, 0, 0},
    {"-dumbSched", 0, 0, 0},
    {"-sigstop", 0, 0, 0},
    {"-broadcast", 0, 0, 0},
    {"-once", 0, 0, 0},
    {"-shmem", 0, 0, 0},
    {"-quiet", 0, 0, 0},
    {"+render", 0, 0, 0},
    {"-keeptty", 0, 0, 0},
    {"-novtswitch", 0, 0, 0},
    {"-sharevts", 0, 0, 0},
    {"c", 0, 1, 1},
    {"-terminate", 0, 1, 1},
    {"-verbose", 0, 1, 1},
    {"-logverbose", 0, 1, 1},
    {"-background", 0, 1, 0},
    {"-multicast", 0, 2, 0},
    {"+accessx", 0, 4, 1},
    {"-accessx", 0, 4, 1},
    {"-pixdepths", 1, 7, 1},
    {"-a", 1, 0, 0},
    {"-audit", 1, 0, 0},
    {"-auth", 1, 0, 0},
    {"-cc", 1, 0, 0},
    {"-deferglyphs", 1, 0, 0},
    {"-dpi", 1, 0, 0},
    {"-f", 1, 0, 0},
    {"-fakescreenfps", 1, 0, 0},
    {"-fp", 1, 0, 0},
    {"-ld", 1, 0, 0},
    {"-lf", 1, 0, 0},
    {"-ls", 1, 0, 0},
    {"-maxclients", 1, 0, 0},
    {"-nolisten", 1, 0, 0},
    {"-listen", 1, 0, 0},
    {"-p", 1, 0, 0},
    {"-render", 1, 0, 0},
    {"-s", 1, 0, 0},
    {"-seat", 1, 0, 0},
    {"-t", 1, 0, 0},
    {"-maxbigreqsize", 1, 0, 0},
    {"-schedInterval", 1, 0, 0},
    {"+extension", 1, 0, 0},
    {"-extension", 1, 0, 0},
    {"-query", 1, 0, 0},
    {"-indirect", 1, 0, 0},
    {"-port", 1, 0, 0},
    {"-from", 1, 0, 0},
    {"-class", 1, 0, 0},
    {"-cookie", 1, 0, 0},
    {"-displayID", 1, 0, 0},
    {"-ardelay", 1, 0, 0},
    {"-arinterval", 1, 0, 0},
    {"-linebias", 1, 0, 0},
    {"-blackpixel", 1, 0, 0},
    {"-whitepixel", 1, 0, 0},
    {"-fbdir", 1, 0, 0},
    {"-depth", 1, 0, 0},
    {"-co", 1, 0, 0},
    {"-to", 1, 0, 0},
    {"-x", 1, 0, 0},
    {"-logfile", 1, 0, 0},
    {"-xkbdir", 1, 0, 0},
    {"-xkbmap", 1, 0, 0},
    {"-displayfd", 1, 0, 0},
    {"-screen", 2, 0, 0},
};

// How many of argv[i+1..] belong to Xvfb option argv[i], or -1.
static int xvfb_arity(int argc, char **argv, int i) {
    const char *a = argv[i];
    if (!strncmp(a, "tty", 3)) return 0;
    for (size_t k = 0; k < sizeof xopts / sizeof xopts[0]; k++) {
        if (strcmp(a, xopts[k].name)) continue;
        int n = xopts[k].n;
        for (int j = 0; j < xopts[k].opt && i + n + 1 < argc; j++) {
            const char *v = argv[i + n + 1];
            if (!*v || *v == '-' || *v == '+' || *v == ':') break;
            char *end;
            strtod(v, &end);
            if (xopts[k].numeric && *end) break;
            n++;
        }
        return n;
    }
    return -1;
}

// The display's depth: bits per colour channel x 3, from its pixel encoding.
static unsigned display_depth(CGDirectDisplayID id) {
    CGDisplayModeRef m = CGDisplayCopyDisplayMode(id);
    if (!m) return 0;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CFStringRef enc = CGDisplayModeCopyPixelEncoding(m);
#pragma clang diagnostic pop
    CGDisplayModeRelease(m);
    if (!enc) return 0;
    unsigned r = 0;
    for (CFIndex i = 0; i < CFStringGetLength(enc); i++) r += CFStringGetCharacterAtIndex(enc, i) == 'R';
    CFRelease(enc);
    return r * 3;
}

// The display's HDR headroom (1 = SDR), or -1 when AppKit does not list it.
static double display_edr(CGDirectDisplayID id) {
    for (NSScreen *s in NSScreen.screens)
        if ([s.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == id)
            return s.maximumPotentialExtendedDynamicRangeColorComponentValue;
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

static int g_displayfd = -1;
static unsigned g_scale = 1;
static double g_refresh = 60.0, g_ppi = 0;
static BOOL g_p3 = YES, g_geometry = NO;
static NSString *g_name = @"Virtual Display";

// Create screen k's display and start waiting for it; the change lock is
// held from here until it is up.
static void bring_up(int k);

static void up_done(void) {
    char out[MAX_SCREENS * 64] = {0};
    for (int k = 0; k < g_nscr; k++) {
        vscreen *v = &g_scr[k];
        char line[96];
        if (g_geometry) {
            CGRect b = CGDisplayBounds(v->did);
            snprintf(line, sizeof line, "%u %.0f %.0f %.0f %.0f %u\n", v->did,
                     b.origin.x, b.origin.y, b.size.width, b.size.height, g_scale);
        } else {
            snprintf(line, sizeof line, k + 1 < g_nscr ? "%u " : "%u\n", v->did);
        }
        strlcat(out, line, sizeof out);
    }
    int fd = g_displayfd >= 0 ? g_displayfd : STDOUT_FILENO;
    size_t n = strlen(out);
    if (write(fd, out, n) != (ssize_t)n) die("could not write the display number");
    if (g_displayfd >= 0 && g_displayfd != STDOUT_FILENO) close(g_displayfd);
}

static void bring_up(int k) {
    vscreen *v = &g_scr[k];
    unsigned pxw = v->w * g_scale, pxh = v->h * g_scale;
    // Pixel density of current Apple panels: ~218 ppi Retina, ~109 at 1x.
    double ppi = g_ppi > 0 ? g_ppi : g_scale == 2 ? 218.0 : 109.0;

    CGVirtualDisplayDescriptor *desc = [[CGVirtualDisplayDescriptor alloc] init];
    desc.queue = dispatch_get_main_queue();
    desc.name = g_name;
    desc.maxPixelsWide = pxw;
    desc.maxPixelsHigh = pxh;
    desc.sizeInMillimeters = CGSizeMake(pxw / ppi * 25.4, pxh / ppi * 25.4);
    desc.vendorID = 0x1234;
    desc.productID = 0x5678;
    desc.serialNum = 0x56460000u + claim_slot();  // 'VF' + slot
    if (g_p3) {  // Display P3, D65 white: what Apple's own panels report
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
        fputs("vfb: the system removed a virtual display\n", stderr);
        exit(3);
    };

    change_begin();  // released once the display is up, or at exit
    CGVirtualDisplay *display = [[CGVirtualDisplay alloc] initWithDescriptor:desc];
    if (!display || !display.displayID)
        die("could not create a virtual display (no GUI session? run inside the "
            "logged-in user's session, e.g. from a LaunchAgent)");

    CGVirtualDisplaySettings *settings = [[CGVirtualDisplaySettings alloc] init];
    settings.hiDPI = g_scale == 2 ? 1 : 0;
    CGVirtualDisplayMode *mode = [CGVirtualDisplayMode alloc];
    if (v->depth == 30) {
        if (![mode respondsToSelector:@selector(initWithWidth:height:refreshRate:transferFunction:)])
            die("screen %u: depth 30 needs HDR virtual displays, which this macOS lacks", v->n);
        mode = [mode initWithWidth:v->w height:v->h refreshRate:g_refresh transferFunction:1];
    } else {
        mode = [mode initWithWidth:v->w height:v->h refreshRate:g_refresh];
    }
    settings.modes = @[mode];
    if (![display applySettings:settings]) die("applySettings failed");
    v->settings = settings;
    v->did = display.displayID;
    v->disp = display;  // the only reference
    v->deadline = CFAbsoluteTimeGetCurrent() + READY_TIMEOUT_S;
    trace("screen %u: display %u", v->n, v->did);

    // Report the displays once WindowServer has each online in its mode, then
    // keep it in that mode. Held in g_sources so it lives as long as vfb.
    __block dispatch_source_t poll = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                            dispatch_get_main_queue());
    // On Intel VMs a reused identity can come online in a 1x1 placeholder
    // mode that never clears by itself. A switch made in its first ~0.5 s
    // reports success and is lost (23/25 rounds); one made after
    // PLACEHOLDER_S takes (50/50). So wait for a real mode or that long,
    // and switch again if a switch has not taken.
    static char last[96];  // the last traced state
    CGDirectDisplayID did = v->did;
    unsigned width = v->w, height = v->h, scale = g_scale;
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
        if (v->up) {
            // macOS can change it later: adding a display restores the modes
            // it saved for that set of displays, which may be another size or
            // scale (a 2x screen went 1x when a second vfb came up). Put the
            // mode asked for back.
            if (CGDisplayIsOnline(did) && !display_ready(did, width, height, scale) &&
                t - v->switched_at > RESWITCH_S) {
                trace("screen %u: display %u left its mode; switching back", v->n, did);
                switch_mode(did, width, height, scale);
                v->switched_at = CFAbsoluteTimeGetCurrent();
            }
            return;
        }
        if (CGDisplayIsOnline(did) && !display_ready(did, width, height, scale)) {
            CGDisplayModeRef m = CGDisplayCopyDisplayMode(did);
            if (m) {  // online in some other mode: the identity's last one
                BOOL placeholder = CGDisplayModeGetPixelWidth(m) <= 1;
                CGDisplayModeRelease(m);
                if (!v->online_at) v->online_at = t;
                if ((!placeholder || t - v->online_at > PLACEHOLDER_S) &&
                    (!v->switches || t - v->switched_at > RESWITCH_S) && v->switches < MAX_SWITCHES) {
                    switch_mode(did, width, height, scale);
                    v->switches++;
                    v->switched_at = CFAbsoluteTimeGetCurrent();
                }
            }
        }
        if (display_ready(did, width, height, scale)) {
            v->up = YES;
            dispatch_source_set_timer(poll, dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC),
                                      500 * NSEC_PER_MSEC, 100 * NSEC_PER_MSEC);
            change_end();  // up: the next change may start
            if (v->depth == 30) {
                double edr = display_edr(did);
                if (edr >= 0 && edr <= 1)
                    die("screen %u: macOS did not make display %u HDR, so browsers would report "
                        "depth 24, not 30", v->n, did);
            } else {
                unsigned depth = display_depth(did);
                if (v->depth && depth && v->depth != depth)
                    die("screen %u: macOS gave display %u depth %u, not %u", v->n, did, depth, v->depth);
            }
            if (k + 1 < g_nscr) bring_up(k + 1);
            else up_done();
        } else if (CFAbsoluteTimeGetCurrent() > v->deadline) {
            dispatch_source_cancel(poll);
            CGDisplayModeRef m = CGDisplayCopyDisplayMode(did);
            die("display %u not ready in %.0fs (online=%d mode=%zux%zu px=%zux%zu, want %ux%u px=%ux%u, %d switches)",
                did, READY_TIMEOUT_S, CGDisplayIsOnline(did),
                m ? CGDisplayModeGetWidth(m) : 0, m ? CGDisplayModeGetHeight(m) : 0,
                m ? CGDisplayModeGetPixelWidth(m) : 0, m ? CGDisplayModeGetPixelHeight(m) : 0,
                width, height, width * scale, height * scale, v->switches);
        }
    });
    dispatch_source_set_timer(poll, DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC, 20 * NSEC_PER_MSEC);
    dispatch_resume(poll);
    keep(poll);
}

// Several screens: one child vfb per screen. In one process only the first
// display is usable: CoreGraphics never shows this process a mode for the
// ones made after it (online, mode NULL; with a reconfiguration callback or
// as an NSApplication, not even for the first; 2026-11-27), so they are
// never switched into the size asked for. Each child holds one display and
// reports it; this process holds the children's stdin, so when it exits,
// however it exits, they see EOF (and their parent watch fires) and remove
// theirs.
extern char **environ;
static pid_t g_child[MAX_SCREENS];
static int g_child_in[MAX_SCREENS], g_child_out[MAX_SCREENS];
static BOOL g_exiting;

static void stop_children(void) {
    g_exiting = YES;
    for (int k = g_nscr - 1; k >= 0; k--) {  // last first, like remove_display
        if (!g_child[k]) continue;
        close(g_child_in[k]);
        while (waitpid(g_child[k], NULL, 0) < 0 && errno == EINTR) {}
        g_child[k] = 0;
    }
}

static void spawn_children(void) {
    static char exe[PATH_MAX];
    uint32_t size = sizeof exe;
    if (_NSGetExecutablePath(exe, &size)) die("cannot find my own path");
    atexit(stop_children);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char out[MAX_SCREENS * 96] = {0};
        for (int k = 0; k < g_nscr; k++) {
            vscreen *v = &g_scr[k];
            char geom[48], scale[8], refresh[32], ppi[32];
            snprintf(geom, sizeof geom, v->depth ? "%ux%ux%u" : "%ux%u", v->w, v->h, v->depth);
            snprintf(scale, sizeof scale, "%u", g_scale);
            snprintf(refresh, sizeof refresh, "%g", g_refresh);
            snprintf(ppi, sizeof ppi, "%g", g_ppi);
            char *args[] = {exe, "-screen", "0", geom, "-displayfd", "1", "-report", "geometry", "-eofexit",
                            "-scale", scale, "-refresh", refresh, "-gamut", g_p3 ? "p3" : "srgb",
                            "-name", (char *)g_name.UTF8String, g_ppi > 0 ? "-dpi" : NULL, ppi, NULL};
            int in[2], rep[2];
            if (pipe(in) || pipe(rep)) die("pipe: %s", strerror(errno));
            fcntl(in[1], F_SETFD, FD_CLOEXEC);  // the other children must not hold it
            fcntl(rep[0], F_SETFD, FD_CLOEXEC);
            posix_spawn_file_actions_t fa;
            posix_spawn_file_actions_init(&fa);
            posix_spawn_file_actions_adddup2(&fa, in[0], STDIN_FILENO);
            posix_spawn_file_actions_adddup2(&fa, rep[1], STDOUT_FILENO);
            pid_t pid;
            setenv("VFB_CHILD", "1", 1);
            int e = posix_spawn(&pid, exe, &fa, NULL, args, environ);
            unsetenv("VFB_CHILD");
            posix_spawn_file_actions_destroy(&fa);
            close(in[0]); close(rep[1]);
            if (e) die("cannot start %s: %s", exe, strerror(e));
            g_child[k] = pid;
            g_child_in[k] = in[1];

            char line[96] = {0};
            size_t n = 0;
            while (n < sizeof line - 1) {
                ssize_t r = read(rep[0], line + n, 1);
                if (r < 0 && errno == EINTR) continue;
                if (r <= 0 || line[n] == '\n') break;
                n++;
            }
            g_child_out[k] = rep[0];  // kept for the settle check below
            line[n] = 0;
            unsigned did;
            if (sscanf(line, "%u", &did) != 1) {
                int st = 0;
                waitpid(pid, &st, 0);
                g_child[k] = 0;
                // its own error is already on stderr
                die("screen %u: no display (exit %d)", v->n, WIFEXITED(st) ? WEXITSTATUS(st) : -1);
            }
            v->did = did;
            trace("screen %u: display %u (pid %d)", v->n, did, pid);

            // A child that exits by itself lost its display: so does this vfb.
            dispatch_source_t w = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)pid,
                                                         DISPATCH_PROC_EXIT, dispatch_get_main_queue());
            dispatch_source_set_event_handler(w, ^{
                if (g_exiting) return;
                fprintf(stderr, "vfb: screen %u's display was removed\n", v->n);
                exit(3);
            });
            dispatch_resume(w);
            dispatch_sync(dispatch_get_main_queue(), ^{ keep(w); });
        }
        // Adding a display can move the others or change their modes, which
        // their vfbs then put back. Report once every display has been in its
        // mode for SETTLED_S in a row, as each child sees it.
        double settled = 0, end = now_s() + READY_TIMEOUT_S;
        while (settled < SETTLED_S) {
            BOOL all = YES;
            for (int k = 0; k < g_nscr; k++) {
                char a[4] = {0};
                if (write(g_child_in[k], "?", 1) != 1 || read(g_child_out[k], a, 2) != 2)
                    die("screen %u: its vfb stopped", g_scr[k].n);
                if (a[0] != '1') all = NO;
            }
            settled = all ? settled + 0.1 : 0;
            if (now_s() > end) die("the displays did not all keep their modes for %.0fs", SETTLED_S);
            usleep(100 * 1000);
        }
        for (int k = 0; k < g_nscr; k++) close(g_child_out[k]);
        // This process has not asked CoreGraphics anything before, so this
        // first answer is current (a process's later answers can be stale).
        for (int k = 0; k < g_nscr; k++) {
            vscreen *v = &g_scr[k];
            char rl[100];
            if (g_geometry) {
                CGRect b = CGDisplayBounds(v->did);
                snprintf(rl, sizeof rl, "%u %.0f %.0f %.0f %.0f %u\n", v->did,
                         b.origin.x, b.origin.y, b.size.width, b.size.height, g_scale);
            } else {
                snprintf(rl, sizeof rl, k + 1 < g_nscr ? "%u " : "%u\n", v->did);
            }
            strlcat(out, rl, sizeof out);
        }
        char *report = strdup(out);
        dispatch_async(dispatch_get_main_queue(), ^{
            int fd = g_displayfd >= 0 ? g_displayfd : STDOUT_FILENO;
            size_t len = strlen(report);
            if (write(fd, report, len) != (ssize_t)len) die("could not write the display numbers");
            free(report);
            if (g_displayfd >= 0 && g_displayfd != STDOUT_FILENO) close(g_displayfd);
        });
    });
}

static double positive(const char *opt, const char *v) {
    char *end;
    double f = strtod(v, &end);
    if (*end || !(f > 0)) die("%s must be a positive number", opt);
    return f;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        g_t0 = CFAbsoluteTimeGetCurrent();
        g_debug = getenv("VFB_DEBUG") && *getenv("VFB_DEBUG") && strcmp(getenv("VFB_DEBUG"), "0");
        BOOL parentwatch = YES, eofexit = NO;

        for (int i = 1; i < argc; i++) {
            const char *a = argv[i];
#define NEXT() (i + 1 < argc ? argv[++i] : (die("%s needs a value", a), (char *)NULL))
            if (a[0] == ':') {
                // Xvfb's display number. Ours is the CGDirectDisplayID the
                // system assigns, so a requested number is ignored.
            } else if (!strcmp(a, "-I")) {
                break;  // Xvfb ignores the rest of the command line
            } else if (!strcmp(a, "-displayfd")) {
                g_displayfd = atoi(NEXT());
            } else if (!strcmp(a, "-screen")) {
                const char *sn = NEXT(), *g = NEXT();
                char *end;
                long n = strtol(sn, &end, 10);
                if (*end || n < 0) die("bad screen number '%s'", sn);
                unsigned w = 0, h = 0, depth = 0;
                char x1, x2, extra;
                int got = sscanf(g, "%u%c%u%c%u%c", &w, &x1, &h, &x2, &depth, &extra);
                if (!(got == 3 || got == 5) || (x1 | 0x20) != 'x' || (got == 5 && (x2 | 0x20) != 'x') || !w || !h)
                    die("bad -screen geometry '%s' (want WxH or WxHxD)", g);
                if (got == 5 && depth != 24 && depth != 30)
                    die("depth %u: macOS displays are 24 (SDR) or 30 (HDR)", depth);
                int k = 0;
                while (k < g_nscr && g_scr[k].n != (unsigned)n) k++;
                if (k < g_nscr) die("screen %ld given twice", n);
                if (g_nscr == MAX_SCREENS) die("at most %d screens", MAX_SCREENS);
                g_scr[g_nscr++] = (vscreen){.n = (unsigned)n, .w = w, .h = h, .depth = depth};
            } else if (!strcmp(a, "-scale")) {
                double f = positive(a, NEXT());
                if (f != 1 && f != 2) die("-scale must be 1 or 2");
                g_scale = (unsigned)f;
            } else if (!strcmp(a, "-dpi")) {
                g_ppi = positive(a, NEXT());
            } else if (!strcmp(a, "-refresh") || !strcmp(a, "-fakescreenfps")) {
                g_refresh = positive(a, NEXT());
            } else if (!strcmp(a, "-gamut")) {
                const char *g = NEXT();
                if (!strcmp(g, "p3")) g_p3 = YES;
                else if (!strcmp(g, "srgb")) g_p3 = NO;
                else die("-gamut must be p3 or srgb");
            } else if (!strcmp(a, "-name")) {
                g_name = [NSString stringWithUTF8String:NEXT()];
            } else if (!strcmp(a, "-match")) {
                NEXT();  // Windows only
            } else if (!strcmp(a, "-report")) {
                const char *r = NEXT();
                if (strcmp(r, "geometry")) die("-report takes 'geometry'");
                g_geometry = YES;
            } else if (!strcmp(a, "-eofexit")) {
                eofexit = YES;
            } else if (!strcmp(a, "-noparentwatch")) {
                parentwatch = NO;
            } else if (!strcmp(a, "-h") || !strcmp(a, "-help") || !strcmp(a, "--help")) {
                usage();
            } else {
                int n = xvfb_arity(argc, argv, i);
                if (n < 0) die("unknown option '%s'", a);
                if (i + n >= argc) die("%s needs %d value(s)", a, n);
                i += n;
            }
#undef NEXT
        }
        if (!g_nscr) g_scr[g_nscr++] = (vscreen){.n = 0, .w = 1920, .h = 1080};
        // Screens in number order, as Xvfb numbers them.
        for (int a = 1; a < g_nscr; a++)
            for (int b = a; b > 0 && g_scr[b - 1].n > g_scr[b].n; b--) {
                vscreen t = g_scr[b]; g_scr[b] = g_scr[b - 1]; g_scr[b - 1] = t;
            }

        if (getenv("VFB_DRYRUN") && *getenv("VFB_DRYRUN")) {
            for (int k = 0; k < g_nscr; k++)
                printf("screen %u %ux%ux%u refresh %g scale %u\n", g_scr[k].n, g_scr[k].w, g_scr[k].h,
                       g_scr[k].depth ? g_scr[k].depth : 24, g_refresh, g_scale);
            return 0;
        }
        atexit(remove_display);

        // Stop on SIGTERM/SIGINT/SIGHUP; exiting removes the displays.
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
            BOOL child = getenv("VFB_CHILD") != NULL;  // set by spawn_children
            unsetenv("VFB_CHILD");
            dispatch_source_set_event_handler(in, ^{
                char buf[256];
                ssize_t n = read(STDIN_FILENO, buf, sizeof buf);
                if (n <= 0) exit(0);
                // The parent's "?": is the display up and in its mode now?
                if (child && memchr(buf, '?', (size_t)n)) {
                    vscreen *v = &g_scr[0];
                    BOOL ok = v->up && display_ready(v->did, v->w, v->h, g_scale);
                    if (write(STDOUT_FILENO, ok ? "1\n" : "0\n", 2) != 2) exit(0);
                }
            });
            dispatch_resume(in);
            keep(in);
        }

        if (g_nscr > 1) spawn_children();
        else bring_up(0);
        dispatch_main();
    }
}
