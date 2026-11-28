//go:build windows

// vfb for Windows: an Xvfb-compatible front end to the Virtual Display Driver
// (github.com/VirtualDrivers/Virtual-Display-Driver), an Indirect Display
// Driver whose monitors Windows composites on the real GPU.
//
// The driver cannot add or remove one monitor at a time (its monitor count is
// global and changing it reloads the device), so its monitors are a pool set
// up once (scripts/install-windows.ps1). Each vfb process claims a free one
// with a session-local mutex, which Windows releases when the process dies,
// sets the requested mode, reports the display number and waits.
//
//	vfb [:N] [-displayfd 1] [-screen 0 WxH[xD]] [-refresh HZ] [-match ID]
//	    [-report geometry] [-eofexit] [-noparentwatch] [Xvfb flags, ignored]
//	vfb list
//	vfb detach N
//
// The display number is N of \\.\DISPLAYN, the GDI device name a client
// matches against its monitors. With -report geometry the line is
// "N X Y W H SCALE": the monitor's rectangle on the desktop in pixels and
// the scale Windows gives it (its effective DPI / 96, e.g. 2 at 200%), so a
// window that fills it is W/SCALE x H/SCALE in the browser's CSS pixels.
//
// A vfb that is killed (TerminateProcess) cannot detach its monitor. It
// leaves a marker, %LOCALAPPDATA%\vfb\DISPLAYn.attached, so the next vfb to
// claim that monitor knows the attach was vfb's and detaches it when it is
// done; a pool monitor someone attached by hand has no marker and stays.
//
// -eofexit stops vfb when its stdin closes. That is the graceful stop on
// Windows, where a console-less child gets no signal, and it lets vfb detach
// a monitor it attached; TerminateProcess cannot.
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
		if d.monitor != "" && strings.Contains(strings.ToUpper(d.monitor), strings.ToUpper(match)) {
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

func claimed(d display) bool {
	h, _, err := procCreateMutexW.Call(0, 0, uintptr(unsafe.Pointer(utf16(`Local\vfb-DISPLAY`+strconv.Itoa(d.number)))))
	if h != 0 {
		defer syscall.CloseHandle(syscall.Handle(h))
	}
	errno, ok := err.(syscall.Errno)
	return ok && errno == errorAlreadyExists
}

func setMode(d display, width, height, refresh uint32, all []display) {
	have := modes(d.name)
	found := false
	var avail []string
	for _, m := range have {
		s := fmt.Sprintf("%dx%d@%d", m.PelsWidth, m.PelsHeight, m.DisplayFrequency)
		if len(avail) == 0 || avail[len(avail)-1] != s {
			avail = append(avail, s)
		}
		if m.PelsWidth == width && m.PelsHeight == height && (refresh == 0 || m.DisplayFrequency == refresh) {
			found = true
		}
	}
	if !found {
		want := fmt.Sprintf("%dx%d", width, height)
		if refresh != 0 {
			want += fmt.Sprintf("@%d", refresh)
		}
		die(1, "%s has no %s mode; add it to the driver's vdd_settings.xml (available: %s)",
			d.name, want, strings.Join(avail, ", "))
	}

	dm := d.current
	dm.Size = uint16(unsafe.Sizeof(dm))
	dm.DriverExtra = 0
	dm.PelsWidth, dm.PelsHeight = width, height
	dm.Fields = dmPelsWidth | dmPelsHeight | dmPosition
	if refresh != 0 {
		dm.DisplayFrequency = refresh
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

// cleanup runs before a normal exit: by signal or when the parent exits.
// A killed vfb cannot run it; the next vfb re-attaches the monitor anyway.
var cleanup = func() {}

func exit(code int) {
	cleanup()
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
	fmt.Fprintln(os.Stderr, "usage: vfb [:N] [-displayfd 1] [-screen 0 WxH[xD]] [-refresh HZ] [-match ID]\n           [-report geometry] [-eofexit] [-noparentwatch]\n       vfb list [-match ID]\n       vfb detach N")
	os.Exit(2)
}

// Xvfb flags we accept and ignore, and how many values each takes.
var ignored = map[string]int{
	"-ac": 0, "-nocursor": 0, "-br": 0, "-wr": 0, "-noreset": 0, "-nolock": 0, "-terminate": 0, "-quiet": 0,
	"-nolisten": 1, "-listen": 1, "-extension": 1, "+extension": 1, "-fp": 1, "-dpi": 1, "-fbdir": 1,
	"-shmem": 1, "-auth": 1, "-pixdepths": 1, "-depth": 1, "-cc": 1, "-fakescreenfps": 1,
	// macOS-only options, so one command line works on both.
	"-scale": 1, "-gamut": 1, "-name": 1,
}

func main() {
	// Physical pixels everywhere, and the real DPI of each monitor.
	procSetDpiAwarenessContext.Call(dpiAwarePerMonitorV2)
	args := os.Args[1:]
	match := defaultMatch
	if len(args) == 2 && args[0] == "detach" {
		n, err := strconv.Atoi(strings.TrimPrefix(args[1], ":"))
		if err != nil {
			usage()
		}
		detach(`\\.\DISPLAY` + strconv.Itoa(n))
		os.Remove(marker(n))
		return
	}
	list := len(args) > 0 && args[0] == "list"
	if list {
		args = args[1:]
	}
	var width, height, refresh uint32 = 1920, 1080, 0
	parentwatch := true
	geometry, eofexit := false, false

	for i := 0; i < len(args); i++ {
		a := args[i]
		next := func() string {
			if i+1 >= len(args) {
				usage()
			}
			i++
			return args[i]
		}
		switch {
		case strings.HasPrefix(a, ":"):
			// Xvfb's display number; ours is whichever pool monitor is free.
		case a == "-displayfd":
			if fd, err := strconv.Atoi(next()); err != nil || fd != 1 {
				die(2, "-displayfd: only 1 (stdout) is supported on Windows")
			}
		case a == "-screen":
			next()
			g := strings.Split(strings.ToLower(next()), "x")
			if len(g) < 2 {
				die(2, "bad -screen geometry (want WxH or WxHxD)")
			}
			w, e1 := strconv.Atoi(g[0])
			h, e2 := strconv.Atoi(g[1])
			if e1 != nil || e2 != nil || w <= 0 || h <= 0 {
				die(2, "bad -screen geometry (want WxH or WxHxD)")
			}
			width, height = uint32(w), uint32(h)
		case a == "-refresh":
			f, err := strconv.ParseFloat(next(), 64)
			if err != nil || f <= 0 {
				die(2, "-refresh must be a positive number")
			}
			refresh = uint32(f + 0.5)
		case a == "-match":
			match = next()
		case a == "-report":
			if next() != "geometry" {
				die(2, "-report takes 'geometry'")
			}
			geometry = true
		case a == "-eofexit":
			eofexit = true
		case a == "-noparentwatch":
			parentwatch = false
		case a == "-h" || a == "-help" || a == "--help":
			usage()
		default:
			n, ok := ignored[a]
			if !ok {
				die(2, "unknown option '%s'", a)
			}
			for ; n > 0; n-- {
				next()
			}
		}
	}

	pool := virtual(match)
	if list {
		for _, d := range pool {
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
		return
	}
	if len(pool) == 0 {
		die(1, "no virtual monitors matching %q; install the Virtual Display Driver (scripts/install-windows.ps1)", match)
	}

	if parentwatch {
		watchParent()
	}
	var mine *display
	for i := range pool {
		if claim(pool[i]) {
			mine = &pool[i]
			break
		}
	}
	if mine == nil {
		die(1, "all %d virtual monitors are in use; raise <monitors><count> in vdd_settings.xml", len(pool))
	}

	// Ours to detach at exit if we attach it, or if a vfb that was killed
	// attached it and left the marker.
	if !mine.attached || hasMarker(mine.number) {
		markAttached(mine.number)
		name, n := mine.name, mine.number
		cleanup = func() {
			detach(name)
			os.Remove(marker(n))
		}
	}
	setMode(*mine, width, height, refresh, displays())

	if eofexit {
		go func() {
			io.Copy(io.Discard, os.Stdin)
			exit(0)
		}()
	}

	deadline := time.Now().Add(readyTimeout)
	var dm devMode
	for {
		var ok bool
		dm, ok = currentMode(mine.name)
		if ok && dm.PelsWidth == width && dm.PelsHeight == height && (refresh == 0 || dm.DisplayFrequency == refresh) {
			break
		}
		if time.Now().After(deadline) {
			die(1, "%s not in %dx%d after %s (now %dx%d@%d)", mine.name, width, height, readyTimeout,
				dm.PelsWidth, dm.PelsHeight, dm.DisplayFrequency)
		}
		time.Sleep(50 * time.Millisecond)
	}
	if geometry {
		scale := scaleAt(dm.PositionX+int32(dm.PelsWidth/2), dm.PositionY+int32(dm.PelsHeight/2))
		fmt.Printf("%d %d %d %d %d %s\n", mine.number, dm.PositionX, dm.PositionY, dm.PelsWidth, dm.PelsHeight,
			strconv.FormatFloat(scale, 'f', -1, 64))
	} else {
		fmt.Printf("%d\n", mine.number)
	}
	os.Stdout.Sync()

	sig := make(chan os.Signal, 1)
	signal.Notify(sig, os.Interrupt, syscall.SIGTERM)
	<-sig
	exit(0)
}
