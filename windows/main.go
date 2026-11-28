//go:build windows

// vfb for Windows: an Xvfb-compatible front end to the Virtual Display Driver
// (github.com/VirtualDrivers/Virtual-Display-Driver), an Indirect Display
// Driver whose monitors Windows composites on the real GPU.
//
// The driver cannot add or remove one monitor at a time (its monitor count is
// global and changing it restarts the device), so its monitors are a pool
// that `vfb setup` installs once (setup.go). Each screen a vfb asks for
// claims a free one with a session-local mutex, which Windows releases when
// the process dies; vfb sets its mode and scale, reports it and waits. Any
// number of vfb processes run at once, each with its own sizes and scales.
//
//	vfb [:N] [-screen S WxH[xD]]... [-dpi DPI | -scale S] [-refresh HZ]
//	    [-displayfd 1] [-report geometry] [-match ID] [-eofexit]
//	    [-noparentwatch] [any other Xvfb option, accepted and ignored]
//	vfb setup [-count N] [-mode WxH[@HZ]]...
//	vfb list
//	vfb detach N
//
// The display number is N of \\.\DISPLAYN, the GDI device name a client
// matches against its monitors; :N asks for that one. vfb prints the numbers
// of its screens on one line. With -report geometry it prints one line per
// screen, "N X Y W H SCALE": the monitor's rectangle on the desktop in pixels
// and its scale (effective DPI / 96), so a window that fills it is
// W/SCALE x H/SCALE in the browser's CSS pixels.
//
// Scale is a Windows step (1, 1.25, 1.5, 1.75, 2, 2.25, 2.5, 3, ... 5; the
// largest falls with the resolution); -dpi 144 is -scale 1.5. vfb sets
// scale 1 when none is given, since Windows otherwise picks one per monitor.
// Depth 24 and 32 are both 32 bits per pixel on Windows.
//
// A vfb that is killed (TerminateProcess) cannot detach its monitors. It
// leaves a marker, %LOCALAPPDATA%\vfb\DISPLAYn.attached, so the next vfb to
// claim that monitor knows the attach was vfb's and detaches it when it is
// done; a pool monitor someone attached by hand has no marker and stays.
//
// -eofexit stops vfb when its stdin closes. That is the graceful stop on
// Windows, where a console-less child gets no signal, and it lets vfb detach
// the monitors it attached; TerminateProcess cannot.
package main

import (
	"fmt"
	"io"
	"os"
	"os/signal"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

var (
	user32   = syscall.NewLazyDLL("user32.dll")
	kernel32 = syscall.NewLazyDLL("kernel32.dll")
	shcore   = syscall.NewLazyDLL("shcore.dll")

	procEnumDisplayDevicesW    = user32.NewProc("EnumDisplayDevicesW")
	procEnumDisplaySettingsW   = user32.NewProc("EnumDisplaySettingsW")
	procChangeDisplaySettingsW = user32.NewProc("ChangeDisplaySettingsExW")
	procCreateMutexW           = kernel32.NewProc("CreateMutexW")
	procSetDpiAwarenessContext = user32.NewProc("SetProcessDpiAwarenessContext")
	procMonitorFromPoint       = user32.NewProc("MonitorFromPoint")
	procGetDpiForMonitor       = shcore.NewProc("GetDpiForMonitor")
)

const (
	displayAttachedToDesktop = 0x1
	displayPrimaryDevice     = 0x4
	enumCurrentSettings      = 0xFFFFFFFF

	dmPosition         = 0x20
	dmBitsPerPel       = 0x40000
	dmPelsWidth        = 0x80000
	dmPelsHeight       = 0x100000
	dmDisplayFrequency = 0x400000

	cdsUpdateRegistry = 0x1
	cdsNoReset        = 0x10000000

	errorAlreadyExists = 183
	synchronize        = 0x00100000

	dpiAwarePerMonitorV2 = ^uintptr(3) // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 (-4)
	monitorDefaultToNull = 0
	mdtEffectiveDPI      = 0

	readyTimeout = 15 * time.Second
	// The driver's monitors report this EDID manufacturer/product.
	defaultMatch = "MTT1337"
)

type displayDevice struct {
	Cb           uint32
	DeviceName   [32]uint16
	DeviceString [128]uint16
	StateFlags   uint32
	DeviceID     [128]uint16
	DeviceKey    [128]uint16
}

// DEVMODEW, display variant of the union; 220 bytes.
type devMode struct {
	DeviceName       [32]uint16
	SpecVersion      uint16
	DriverVersion    uint16
	Size             uint16
	DriverExtra      uint16
	Fields           uint32
	PositionX        int32
	PositionY        int32
	Orientation      uint32
	FixedOutput      uint32
	Color            int16
	Duplex           int16
	YResolution      int16
	TTOption         int16
	Collate          int16
	FormName         [32]uint16
	LogPixels        uint16
	BitsPerPel       uint32
	PelsWidth        uint32
	PelsHeight       uint32
	DisplayFlags     uint32
	DisplayFrequency uint32
	ICMMethod        uint32
	ICMIntent        uint32
	MediaType        uint32
	DitherType       uint32
	Reserved1        uint32
	Reserved2        uint32
	PanningWidth     uint32
	PanningHeight    uint32
}

type display struct {
	name     string // \\.\DISPLAYn
	number   int
	monitor  string // monitor device ID, e.g. MONITOR\MTT1337\{...}
	attached bool
	primary  bool // carries the taskbar: the user's desktop, never vfb's
	current  devMode
}

func die(code int, format string, a ...any) {
	fmt.Fprintf(os.Stderr, "vfb: "+format+"\n", a...)
	exit(code) // detaches a monitor this vfb attached
}

func utf16(s string) *uint16 {
	p, err := syscall.UTF16PtrFromString(s)
	if err != nil {
		die(1, "%v", err)
	}
	return p
}

func currentMode(name string) (devMode, bool) {
	var dm devMode
	dm.Size = uint16(unsafe.Sizeof(dm))
	r, _, _ := procEnumDisplaySettingsW.Call(uintptr(unsafe.Pointer(utf16(name))), enumCurrentSettings,
		uintptr(unsafe.Pointer(&dm)))
	return dm, r != 0
}

func modes(name string) []devMode {
	var out []devMode
	for i := uintptr(0); ; i++ {
		var dm devMode
		dm.Size = uint16(unsafe.Sizeof(dm))
		r, _, _ := procEnumDisplaySettingsW.Call(uintptr(unsafe.Pointer(utf16(name))), i,
			uintptr(unsafe.Pointer(&dm)))
		if r == 0 {
			return out
		}
		out = append(out, dm)
	}
}

// displays lists every display path, attached or not, with its first monitor.
func displays() []display {
	var out []display
	for i := uintptr(0); ; i++ {
		var dd displayDevice
		dd.Cb = uint32(unsafe.Sizeof(dd))
		if r, _, _ := procEnumDisplayDevicesW.Call(0, i, uintptr(unsafe.Pointer(&dd)), 0); r == 0 {
			break
		}
		d := display{
			name:     syscall.UTF16ToString(dd.DeviceName[:]),
			attached: dd.StateFlags&displayAttachedToDesktop != 0,
			primary:  dd.StateFlags&displayPrimaryDevice != 0,
		}
		d.number, _ = strconv.Atoi(strings.TrimPrefix(d.name, `\\.\DISPLAY`))
		var mon displayDevice
		mon.Cb = uint32(unsafe.Sizeof(mon))
		if r, _, _ := procEnumDisplayDevicesW.Call(uintptr(unsafe.Pointer(&dd.DeviceName[0])), 0,
			uintptr(unsafe.Pointer(&mon)), 0); r != 0 {
			d.monitor = syscall.UTF16ToString(mon.DeviceID[:])
		}
		if d.attached {
			d.current, _ = currentMode(d.name)
		}
		out = append(out, d)
	}
	return out
}

func virtual(match string) []display {
	var out []display
	for _, d := range displays() {
		if d.monitor != "" && !d.primary && strings.Contains(strings.ToUpper(d.monitor), strings.ToUpper(match)) {
			out = append(out, d)
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].number < out[j].number })
	return out
}

// claim takes a session-local mutex named for the display. Windows releases
// it when this process exits, however it exits.
func claim(d display) bool {
	h, _, err := procCreateMutexW.Call(0, 1, uintptr(unsafe.Pointer(utf16(`Local\vfb-DISPLAY`+strconv.Itoa(d.number)))))
	if h == 0 {
		die(1, "CreateMutex: %v", err)
	}
	if errno, ok := err.(syscall.Errno); ok && errno == errorAlreadyExists {
		syscall.CloseHandle(syscall.Handle(h))
		return false
	}
	return true // the handle stays open for the life of the process
}

// free counts the displays in pool no vfb has claimed.
func free(pool []display) int {
	n := 0
	for _, d := range pool {
		if !claimed(d) {
			n++
		}
	}
	return n
}

func claimed(d display) bool {
	h, _, err := procCreateMutexW.Call(0, 0, uintptr(unsafe.Pointer(utf16(`Local\vfb-DISPLAY`+strconv.Itoa(d.number)))))
	if h != 0 {
		defer syscall.CloseHandle(syscall.Handle(h))
	}
	errno, ok := err.(syscall.Errno)
	return ok && errno == errorAlreadyExists
}

// hasMode says whether the display offers WxH (at refresh, unless 0).
func hasMode(name string, width, height, refresh uint32) bool {
	for _, m := range modes(name) {
		if m.PelsWidth == width && m.PelsHeight == height && (refresh == 0 || m.DisplayFrequency == refresh) {
			return true
		}
	}
	return false
}

func modeList(name string) string {
	var avail []string
	seen := map[string]bool{}
	for _, m := range modes(name) {
		s := fmt.Sprintf("%dx%d@%d", m.PelsWidth, m.PelsHeight, m.DisplayFrequency)
		if !seen[s] {
			seen[s] = true
			avail = append(avail, s)
		}
	}
	return strings.Join(avail, ", ")
}

func setMode(d display, sc screen, all []display) {
	dm := d.current
	dm.Size = uint16(unsafe.Sizeof(dm))
	dm.DriverExtra = 0
	dm.PelsWidth, dm.PelsHeight = uint32(sc.w), uint32(sc.h)
	dm.BitsPerPel = 32
	dm.Fields = dmPelsWidth | dmPelsHeight | dmPosition | dmBitsPerPel
	if sc.refresh != 0 {
		dm.DisplayFrequency = uint32(sc.refresh)
		dm.Fields |= dmDisplayFrequency
	}
	if !d.attached {
		// Attach to the right of everything else on the desktop.
		right := int32(0)
		for _, o := range all {
			if o.attached && o.current.PositionX+int32(o.current.PelsWidth) > right {
				right = o.current.PositionX + int32(o.current.PelsWidth)
			}
		}
		dm.PositionX, dm.PositionY = right, 0
	}
	r, _, _ := procChangeDisplaySettingsW.Call(uintptr(unsafe.Pointer(utf16(d.name))), uintptr(unsafe.Pointer(&dm)),
		0, cdsUpdateRegistry|cdsNoReset, 0)
	if int32(r) != 0 {
		die(1, "ChangeDisplaySettingsEx(%s) = %d (vfb must run in the interactive desktop session)", d.name, int32(r))
	}
	if r, _, _ := procChangeDisplaySettingsW.Call(0, 0, 0, 0, 0); int32(r) != 0 {
		die(1, "applying display settings = %d", int32(r))
	}
}

// marker is the file that says vfb attached display n and has not detached it.
func marker(n int) string {
	dir := os.Getenv("LOCALAPPDATA")
	if dir == "" {
		dir = os.TempDir()
	}
	return dir + `\vfb\DISPLAY` + strconv.Itoa(n) + ".attached"
}

func markAttached(n int) {
	m := marker(n)
	os.MkdirAll(m[:strings.LastIndex(m, `\`)], 0o700)
	os.WriteFile(m, []byte(strconv.Itoa(os.Getpid())+"\n"), 0o600)
}

func hasMarker(n int) bool {
	_, err := os.Stat(marker(n))
	return err == nil
}

// scaleAt is the scale Windows gives the monitor at a desktop point: its
// effective DPI over 96. The process is per-monitor DPI aware (main), or
// Windows would answer 96 for every monitor.
func scaleAt(x, y int32) float64 {
	// MonitorFromPoint takes a POINT by value: one register on 64-bit
	// Windows, two stack slots (x, then y) on 32-bit.
	var h uintptr
	if unsafe.Sizeof(uintptr(0)) == 8 {
		h, _, _ = procMonitorFromPoint.Call(uintptr(uint64(uint32(x))|uint64(uint32(y))<<32), monitorDefaultToNull)
	} else {
		h, _, _ = procMonitorFromPoint.Call(uintptr(uint32(x)), uintptr(uint32(y)), monitorDefaultToNull)
	}
	if h == 0 {
		return 1
	}
	var dx, dy uint32
	if r, _, _ := procGetDpiForMonitor.Call(h, mdtEffectiveDPI, uintptr(unsafe.Pointer(&dx)), uintptr(unsafe.Pointer(&dy))); r != 0 || dx == 0 {
		return 1
	}
	return float64(dx) / 96
}

// detach removes a display from the desktop, undoing an attach by setMode.
func detach(name string) {
	var dm devMode
	dm.Size = uint16(unsafe.Sizeof(dm))
	dm.Fields = dmPelsWidth | dmPelsHeight | dmPosition
	procChangeDisplaySettingsW.Call(uintptr(unsafe.Pointer(utf16(name))), uintptr(unsafe.Pointer(&dm)),
		0, cdsUpdateRegistry|cdsNoReset, 0)
	procChangeDisplaySettingsW.Call(0, 0, 0, 0, 0)
}

// cleanups run before a normal exit: by signal or when the parent exits.
// A killed vfb cannot run them; the markers let the next vfb finish the job.
var cleanups []func()

func exit(code int) {
	for _, c := range cleanups {
		c()
	}
	os.Exit(code)
}

func parentPID() (uint32, bool) {
	snap, err := syscall.CreateToolhelp32Snapshot(syscall.TH32CS_SNAPPROCESS, 0)
	if err != nil {
		return 0, false
	}
	defer syscall.CloseHandle(snap)
	self := uint32(os.Getpid())
	var e syscall.ProcessEntry32
	e.Size = uint32(unsafe.Sizeof(e))
	for err = syscall.Process32First(snap, &e); err == nil; err = syscall.Process32Next(snap, &e) {
		if e.ProcessID == self {
			return e.ParentProcessID, true
		}
	}
	return 0, false
}

// watchParent exits when the process that started vfb exits, the way Xvfb
// does under setpriv --pdeathsig.
func watchParent() {
	ppid, ok := parentPID()
	if !ok {
		die(1, "could not find the parent process")
	}
	h, err := syscall.OpenProcess(synchronize, false, ppid)
	if err != nil {
		os.Exit(0) // already gone
	}
	go func() {
		syscall.WaitForSingleObject(h, syscall.INFINITE)
		exit(0)
	}()
}

func usage() {
	fmt.Fprintln(os.Stderr, `usage: vfb [:N] [-screen S WxH[xD]]... [-dpi DPI | -scale S] [-refresh HZ]
           [-displayfd 1] [-report geometry] [-match ID] [-eofexit] [-noparentwatch]
           [other Xvfb options, accepted and ignored]
       vfb setup [-count N] [-mode WxH[@HZ]]...
       vfb list [-match ID]
       vfb detach N`)
	os.Exit(2)
}

type screen struct {
	n, w, h, depth, refresh int
}

type config struct {
	display  int // :N, or -1
	screens  []screen
	scale    float64
	refresh  int
	match    string
	fd       int
	geometry bool
	eofexit  bool
	parent   bool
}

// Options vfb has that Xvfb does not; the macOS-only ones are accepted so
// one command line works everywhere.
var vfbOpts = map[string]int{"-refresh": 1, "-scale": 1, "-match": 1, "-report": 1, "-eofexit": 0,
	"-noparentwatch": 0, "-gamut": 1, "-name": 1}

func parse(args []string) config {
	c := config{display: -1, match: defaultMatch, parent: true, fd: -1}
	seen := map[int]bool{}
	for i := 0; i < len(args); i++ {
		a := args[i]
		n, isX := xvfbArity(args, i)
		if !isX {
			var ok bool
			if n, ok = vfbOpts[a]; !ok {
				switch {
				case a == "-I":
					return c.defaults() // Xvfb: ignore the rest of the command line
				case a == "-h" || a == "-help" || a == "--help":
					usage()
				case len(a) > 1 && a[0] == ':':
					d, err := strconv.Atoi(a[1:])
					if err != nil || d < 0 {
						die(2, "bad display %q", a)
					}
					c.display = d
					continue
				}
				die(2, "unknown option '%s'", a)
			}
		}
		if i+n >= len(args) {
			die(2, "%s needs %d value(s)", a, n)
		}
		v := args[i+1 : i+1+n]
		i += n
		switch a {
		case "-screen":
			sn, err := strconv.Atoi(v[0])
			if err != nil || sn < 0 {
				die(2, "bad screen number %q", v[0])
			}
			w, h, d, ok := screenGeometry(v[1])
			if !ok {
				die(2, "bad -screen geometry %q (want WxH or WxHxD)", v[1])
			}
			if d == 0 {
				d = 24
			}
			if d != 24 && d != 32 {
				die(2, "depth %d: Windows displays are 32 bits per pixel, so vfb takes depth 24 or 32", d)
			}
			if seen[sn] {
				die(2, "screen %d given twice", sn)
			}
			seen[sn] = true
			c.screens = append(c.screens, screen{n: sn, w: w, h: h, depth: d})
		case "-dpi":
			f, err := strconv.ParseFloat(v[0], 64)
			if err != nil || f <= 0 {
				die(2, "-dpi must be a positive number")
			}
			c.scale = f / 96
		case "-scale":
			f, err := strconv.ParseFloat(v[0], 64)
			if err != nil || f <= 0 {
				die(2, "-scale must be a positive number")
			}
			c.scale = f
		case "-refresh", "-fakescreenfps":
			f, err := strconv.ParseFloat(v[0], 64)
			if err != nil || f <= 0 {
				die(2, "%s must be a positive number", a)
			}
			c.refresh = int(f + 0.5)
		case "-match":
			c.match = v[0]
		case "-report":
			if v[0] != "geometry" {
				die(2, "-report takes 'geometry'")
			}
			c.geometry = true
		case "-displayfd":
			fd, err := strconv.Atoi(v[0])
			if err != nil || fd != 1 {
				die(2, "-displayfd: only 1 (stdout) is supported on Windows")
			}
			c.fd = fd
		case "-eofexit":
			c.eofexit = true
		case "-noparentwatch":
			c.parent = false
		}
	}
	return c.defaults()
}

func (c config) defaults() config {
	if len(c.screens) == 0 {
		c.screens = []screen{{n: 0, w: 1920, h: 1080, depth: 24}}
	}
	sort.Slice(c.screens, func(i, j int) bool { return c.screens[i].n < c.screens[j].n })
	if c.refresh == 0 {
		c.refresh = 60 // what a real monitor runs at; the driver would pick its first mode
	}
	for i := range c.screens {
		c.screens[i].refresh = c.refresh
	}
	if c.scale == 0 {
		c.scale = 1
	}
	ok := false
	for _, p := range scaleSteps {
		ok = ok || p == percent(c.scale)
	}
	if !ok {
		die(2, "Windows has no %s scale (it has %s; -dpi is 96 x scale)", fmtScale(c.scale), scaleList(len(scaleSteps)-1))
	}
	return c
}

func (sc screen) mode() mode { return mode{sc.w, sc.h, sc.refresh} }

// missingModes are the screens' modes the driver does not offer.
func missingModes(pool []display, c config) []mode {
	var out []mode
	for _, sc := range c.screens {
		if !hasMode(pool[0].name, uint32(sc.w), uint32(sc.h), uint32(sc.refresh)) {
			out = append(out, sc.mode())
		}
	}
	return out
}

func listPool(match string) {
	for _, d := range virtual(match) {
		state := "detached"
		if d.attached {
			state = fmt.Sprintf("%dx%d@%d at %d,%d", d.current.PelsWidth, d.current.PelsHeight,
				d.current.DisplayFrequency, d.current.PositionX, d.current.PositionY)
		}
		use := "free"
		if claimed(d) {
			use = "claimed"
		} else if d.attached && hasMarker(d.number) {
			use = "stale" // a killed vfb left it attached; the next vfb detaches it
		}
		fmt.Printf("%d\t%s\t%s\t%s\n", d.number, use, state, d.monitor)
	}
}

func main() {
	// Physical pixels everywhere, and the real DPI of each monitor.
	procSetDpiAwarenessContext.Call(dpiAwarePerMonitorV2)
	args := os.Args[1:]
	if len(args) > 0 {
		switch args[0] {
		case "detach":
			if len(args) != 2 {
				usage()
			}
			n, err := strconv.Atoi(strings.TrimPrefix(args[1], ":"))
			if err != nil {
				usage()
			}
			detach(`\\.\DISPLAY` + strconv.Itoa(n))
			os.Remove(marker(n))
			return
		case "setup":
			setupCmd(args[1:])
			return
		case "list":
			c := parse(args[1:])
			listPool(c.match)
			return
		}
	}
	c := parse(args)
	if os.Getenv("VFB_DRYRUN") != "" {
		for _, sc := range c.screens {
			fmt.Printf("screen %d %dx%dx%d refresh %d scale %s\n", sc.n, sc.w, sc.h, sc.depth, sc.refresh, fmtScale(c.scale))
		}
		return
	}

	pool := virtual(c.match)
	if free(pool) < len(c.screens) && wakeTargets(c.match, len(c.screens)-free(pool)) {
		pool = virtual(c.match)
	}
	if len(pool) == 0 && c.match == defaultMatch {
		// First run: install the driver (one administrator prompt).
		var want []mode
		for _, sc := range c.screens {
			want = append(want, sc.mode())
		}
		if autoSetup(max(defaultPool, len(c.screens)), want) {
			pool = virtual(c.match)
		}
	}
	if len(pool) == 0 {
		die(1, "no virtual monitors matching %q; run `vfb setup` to install the Virtual Display Driver", c.match)
	}
	if miss := missingModes(pool, c); len(miss) > 0 && c.match == defaultMatch {
		if autoSetup(len(pool), miss) {
			pool = virtual(c.match)
			miss = missingModes(pool, c)
		}
		if len(miss) > 0 {
			die(1, "the driver has no %s mode; run `vfb setup -mode %s` with no vfb display open (available: %s)",
				miss[0], miss[0], modeList(pool[0].name))
		}
	}

	if c.parent {
		watchParent()
	}

	// Claim one monitor per screen; :N takes \\.\DISPLAYN for the first.
	mine := make([]display, 0, len(c.screens))
	if c.display >= 0 {
		found := false
		for _, d := range pool {
			if d.number == c.display {
				found = true
				if !claim(d) {
					die(1, "display :%d is in use by another vfb", c.display)
				}
				mine = append(mine, d)
			}
		}
		if !found {
			die(1, "\\\\.\\DISPLAY%d is not one of the driver's monitors (`vfb list` shows them)", c.display)
		}
	}
	for i := range pool {
		if len(mine) == len(c.screens) {
			break
		}
		if pool[i].number != c.display && claim(pool[i]) {
			mine = append(mine, pool[i])
		}
	}
	if len(mine) < len(c.screens) {
		die(1, "%d of the %d virtual monitors are free, and this vfb needs %d; run `vfb setup -count %d` "+
			"with no vfb display open", len(mine), len(pool), len(c.screens), len(pool)+len(c.screens))
	}

	for k, sc := range c.screens {
		d := mine[k]
		// Ours to detach at exit if we attach it, or if a vfb that was
		// killed attached it and left the marker.
		if !d.attached || hasMarker(d.number) {
			markAttached(d.number)
			name, n := d.name, d.number
			cleanups = append(cleanups, func() {
				detach(name)
				os.Remove(marker(n))
			})
		}
		setMode(d, sc, displays())
		mine[k] = waitMode(d.name, sc)
	}
	if c.eofexit {
		go func() {
			io.Copy(io.Discard, os.Stdin)
			exit(0)
		}()
	}

	var nums, lines []string
	for _, d := range mine {
		dm := d.current
		x, y := dm.PositionX+int32(dm.PelsWidth/2), dm.PositionY+int32(dm.PelsHeight/2)
		if err := setScale(d, c.scale, x, y); err != nil {
			die(1, "%v", err)
		}
		nums = append(nums, strconv.Itoa(d.number))
		lines = append(lines, fmt.Sprintf("%d %d %d %d %d %s", d.number, dm.PositionX, dm.PositionY, dm.PelsWidth,
			dm.PelsHeight, fmtScale(scaleAt(x, y))))
	}
	if c.geometry {
		fmt.Println(strings.Join(lines, "\n"))
	} else {
		fmt.Println(strings.Join(nums, " "))
	}
	os.Stdout.Sync()

	sig := make(chan os.Signal, 1)
	signal.Notify(sig, os.Interrupt, syscall.SIGTERM)
	<-sig
	exit(0)
}

// waitMode waits until a display is in the screen's mode and returns it.
func waitMode(name string, sc screen) display {
	deadline := time.Now().Add(readyTimeout)
	for {
		dm, ok := currentMode(name)
		if ok && int(dm.PelsWidth) == sc.w && int(dm.PelsHeight) == sc.h &&
			(sc.refresh == 0 || int(dm.DisplayFrequency) == sc.refresh) {
			for _, d := range displays() {
				if d.name == name {
					return d
				}
			}
		}
		if time.Now().After(deadline) {
			die(1, "%s not in %dx%d after %s (now %dx%d@%d)", name, sc.w, sc.h, readyTimeout,
				dm.PelsWidth, dm.PelsHeight, dm.DisplayFrequency)
		}
		time.Sleep(50 * time.Millisecond)
	}
}
