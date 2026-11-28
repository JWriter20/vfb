//go:build windows

package main

// vfb setup: installs and configures the Virtual Display Driver, so nobody
// installs it or edits its settings by hand.
//
//	vfb setup [-count N] [-mode WxH[@HZ]]...
//
// The driver reads its monitor count and modes only when its device starts,
// and it offers only the modes in its settings, so setup gives it, up front,
// a pool of monitors and every screen size real devices report (modes.go),
// at the common refresh rates. It adds to settings already there and never
// removes anything (a backup of the old file is kept next to it).
//
// Installing a driver needs an administrator, so setup asks Windows to run
// it elevated: one UAC prompt, the only one. It runs by itself the first
// time vfb finds no driver, and npm runs it when the package is installed.
// VFB_NO_SETUP=1 turns the automatic runs off.
//
// Applying new settings to an installed driver restarts its device, which
// drops every virtual monitor, so setup refuses while a vfb display is open.

import (
	_ "embed"
	"encoding/xml"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

//go:embed setup.ps1
var setupScript []byte

// Virtual Display Driver 25.7.23 (driver 11.30.4.434), pinned by hash.
const (
	vddURL    = "https://github.com/VirtualDrivers/Virtual-Display-Driver/releases/download/25.7.23/VirtualDisplayDriver-x86.Driver.Only.zip"
	vddSHA256 = "e24210692b442b39af763536330ce78b423f19342b7a7792c26de3944e418b3a"
	vddHWID   = `Root\MttVDD`

	defaultPool = 16
)

var (
	shell32             = syscall.NewLazyDLL("shell32.dll")
	procShellExecuteExW = shell32.NewProc("ShellExecuteExW")
	procGetExitCode     = kernel32.NewProc("GetExitCodeProcess")
)

type mode struct{ w, h, hz int } // hz 0: the driver's default rate

func (m mode) String() string {
	s := fmt.Sprintf("%dx%d", m.w, m.h)
	if m.hz != 0 {
		s += "@" + strconv.Itoa(m.hz)
	}
	return s
}

func parseMode(s string) (mode, bool) {
	var m mode
	g, hz, rated := strings.Cut(s, "@")
	w, h, d, ok := screenGeometry(g)
	if !ok || d != 0 {
		return m, false
	}
	m.w, m.h = w, h
	if rated {
		n, err := strconv.Atoi(hz)
		if err != nil || n <= 0 {
			return m, false
		}
		m.hz = n
	}
	return m, true
}

// The driver's settings, as far as setup cares.
type vddSettings struct {
	Count       int `xml:"monitors>count"`
	Resolutions []struct {
		W  int     `xml:"width"`
		H  int     `xml:"height"`
		Hz float64 `xml:"refresh_rate"`
	} `xml:"resolutions>resolution"`
	Rates []int `xml:"global>g_refresh_rate"`
}

func settingsDir() string {
	if v, ok := regString(syscall.HKEY_LOCAL_MACHINE, `SOFTWARE\MikeTheTech\VirtualDisplayDriver`, "VDDPATH"); ok && v != "" {
		return v
	}
	return `C:\VirtualDisplayDriver`
}

func readSettings() (vddSettings, bool) {
	var s vddSettings
	b, err := os.ReadFile(filepath.Join(settingsDir(), "vdd_settings.xml"))
	if err != nil {
		return s, false
	}
	if xml.Unmarshal(b, &s) != nil {
		return s, false
	}
	return s, true
}

// ownedFile, next to the settings, lists the entries setup added, most
// wanted first, so a later setup knows which it may drop to make room.
const ownedFile = "vfb_modes.txt"

func (s vddSettings) entries() []mode {
	var out []mode
	for _, r := range s.Resolutions {
		out = append(out, mode{r.W, r.H, int(r.Hz + 0.5)})
	}
	return out
}

func owned() []mode {
	b, err := os.ReadFile(filepath.Join(settingsDir(), ownedFile))
	if err != nil {
		return nil
	}
	var out []mode
	for _, f := range strings.Fields(string(b)) {
		if m, ok := parseMode(f); ok {
			out = append(out, m)
		}
	}
	return out
}

// driverDevice is the instance ID of the driver's device, if it is installed.
func driverDevice() (string, bool) {
	const enum = `SYSTEM\CurrentControlSet\Enum\ROOT\DISPLAY`
	var k syscall.Handle
	if syscall.RegOpenKeyEx(syscall.HKEY_LOCAL_MACHINE, utf16(enum), 0, syscall.KEY_READ, &k) != nil {
		return "", false
	}
	defer syscall.RegCloseKey(k)
	for i := uint32(0); ; i++ {
		var name [256]uint16
		n := uint32(len(name))
		if syscall.RegEnumKeyEx(k, i, &name[0], &n, nil, nil, nil, nil) != nil {
			return "", false
		}
		sub := syscall.UTF16ToString(name[:n])
		if v, ok := regString(syscall.HKEY_LOCAL_MACHINE, enum+`\`+sub, "HardwareID"); ok &&
			strings.EqualFold(strings.TrimRight(v, "\x00"), vddHWID) {
			return `ROOT\DISPLAY\` + sub, true
		}
	}
}

// regString reads a REG_SZ, or the first string of a REG_MULTI_SZ.
func regString(root syscall.Handle, path, value string) (string, bool) {
	var k syscall.Handle
	if syscall.RegOpenKeyEx(root, utf16(path), 0, syscall.KEY_READ, &k) != nil {
		return "", false
	}
	defer syscall.RegCloseKey(k)
	var typ, n uint32
	if syscall.RegQueryValueEx(k, utf16(value), nil, &typ, nil, &n) != nil || n == 0 {
		return "", false
	}
	buf := make([]uint16, n/2+1)
	if syscall.RegQueryValueEx(k, utf16(value), nil, &typ, (*byte)(unsafe.Pointer(&buf[0])), &n) != nil {
		return "", false
	}
	return syscall.UTF16ToString(buf), true
}

func elevated() bool {
	t, err := syscall.OpenCurrentProcessToken()
	if err != nil {
		return false
	}
	defer t.Close()
	var e, n uint32
	if syscall.GetTokenInformation(t, 20 /* TokenElevation */, (*byte)(unsafe.Pointer(&e)), 4, &n) != nil {
		return false
	}
	return e != 0
}

type shellExecuteInfo struct {
	Size       uint32
	Mask       uint32
	Hwnd       uintptr
	Verb       *uint16
	File       *uint16
	Parameters *uint16
	Directory  *uint16
	Show       int32
	InstApp    uintptr
	IDList     uintptr
	Class      *uint16
	KeyClass   uintptr
	HotKey     uint32
	Icon       uintptr
	Process    syscall.Handle
}

// runElevated runs this vfb with args as administrator (the UAC prompt) and
// returns its exit code.
func runElevated(args []string) (int, error) {
	exe, err := os.Executable()
	if err != nil {
		return 0, err
	}
	var q []string
	for _, a := range args {
		q = append(q, syscall.EscapeArg(a))
	}
	sei := shellExecuteInfo{Mask: 0x40 /* SEE_MASK_NOCLOSEPROCESS */ | 0x400, /* SEE_MASK_FLAG_NO_UI */
		Verb: utf16("runas"), File: utf16(exe), Parameters: utf16(strings.Join(q, " ")), Show: 0}
	sei.Size = uint32(unsafe.Sizeof(sei))
	if r, _, err := procShellExecuteExW.Call(uintptr(unsafe.Pointer(&sei))); r == 0 {
		if errno, ok := err.(syscall.Errno); ok && errno == 1223 { // ERROR_CANCELLED
			return 0, fmt.Errorf("the administrator prompt was declined")
		}
		return 0, fmt.Errorf("running vfb setup as administrator: %v", err)
	}
	defer syscall.CloseHandle(sei.Process)
	syscall.WaitForSingleObject(sei.Process, syscall.INFINITE)
	var code uint32
	procGetExitCode.Call(uintptr(sei.Process), uintptr(unsafe.Pointer(&code)))
	return int(code), nil
}

type setupPlan struct {
	count  int
	modes  []mode // the driver's whole mode list after setup
	owned  []mode // the ones of them setup added
	added  int    // how many of them are new
	rates  []int  // global rates setup removes
	fresh  bool   // the driver is not installed yet
	change bool
}

func (p setupPlan) needed() bool { return p.fresh || p.change }

// plan works out the driver's settings: at least count monitors, and a mode
// list that stays within maxModes. Entries setup did not add are the user's
// and stay. Then come the modes asked for now (extra), the ones asked for
// before, and the base modes, until the list is full; the base modes leave
// modeReserve free for sizes asked for later. Global rates multiply the
// list (every size at every one), so setup removes them.
func plan(count int, extra []mode) (setupPlan, error) {
	_, installed := driverDevice()
	s, ok := readSettings()
	p := setupPlan{fresh: !installed, count: count, rates: s.Rates}
	if ok && s.Count > count {
		p.count = s.Count
	}
	p.change = !ok || s.Count < count || len(s.Rates) > 0
	prev := owned()
	ours := map[mode]bool{}
	for _, m := range prev {
		ours[m] = true
	}
	have := map[mode]bool{}
	in := map[mode]bool{}
	for _, m := range s.entries() {
		have[m] = true
		if !ours[m] && !in[m] {
			in[m] = true
			p.modes = append(p.modes, m)
		}
	}
	user := len(p.modes)
	base := map[mode]bool{}
	for _, m := range baseModes {
		base[m] = true
	}
	take := func(m mode, limit int) bool {
		if m.hz == 0 {
			m.hz = 60
		}
		if in[m] {
			return true
		}
		if len(p.modes) >= limit {
			return false
		}
		in[m] = true
		p.modes = append(p.modes, m)
		p.owned = append(p.owned, m)
		if !have[m] {
			p.added++
		}
		return true
	}
	for _, m := range extra {
		if !take(m, maxModes) {
			return p, fmt.Errorf("the driver offers at most %d modes and its settings list %d of their own, "+
				"so vfb cannot add %s; remove some from %s", maxModes, user, m,
				filepath.Join(settingsDir(), "vdd_settings.xml"))
		}
	}
	for _, m := range prev {
		if !base[m] {
			take(m, maxModes)
		}
	}
	for _, m := range baseModes {
		take(m, maxModes-modeReserve)
	}
	kept := 0
	for _, m := range p.modes {
		if have[m] {
			kept++
		}
	}
	if p.added > 0 || kept < len(have) {
		p.change = true
	}
	return p, nil
}

// setup makes sure the driver is installed with at least count monitors and
// the base modes plus extra. It asks for elevation only if something changes.
func setup(count int, extra []mode, quiet bool) error {
	p, err := plan(count, extra)
	if err != nil {
		return err
	}
	if !p.needed() {
		if !quiet {
			fmt.Fprintln(os.Stderr, "vfb: the Virtual Display Driver is installed and set up")
		}
		return nil
	}
	if !p.fresh {
		for _, d := range virtual(defaultMatch) {
			if claimed(d) {
				return fmt.Errorf("a vfb display (%s) is open; applying the driver's new settings restarts it and "+
					"drops every virtual monitor, so close them and run vfb setup again", d.name)
			}
		}
	}
	// Which monitors were attached before; a restart may attach the rest.
	before := map[int]bool{}
	for _, d := range virtual(defaultMatch) {
		before[d.number] = d.attached
	}
	what := "installing the Virtual Display Driver"
	if !p.fresh {
		what = "updating the Virtual Display Driver's settings"
	}
	ask := ""
	if !elevated() {
		ask = "; Windows asks for an administrator once"
	}
	fmt.Fprintf(os.Stderr, "vfb: %s (%d monitors, %d modes, %d new)%s\n", what, p.count, len(p.modes), p.added, ask)
	if len(p.rates) > 0 {
		fmt.Fprintf(os.Stderr, "vfb: removing the driver's global refresh rates %v: it offers every size at each "+
			"one, and it fails every monitor past %d modes\n", p.rates, maxModes)
	}
	log := filepath.Join(os.TempDir(), fmt.Sprintf("vfb-setup-%d.log", os.Getpid()))
	defer os.Remove(log)
	join := func(ms []mode) string {
		var out []string
		for _, m := range ms {
			out = append(out, m.String())
		}
		return strings.Join(out, ",")
	}
	args := []string{"setup", "-elevated", log, "-count", strconv.Itoa(p.count),
		"-modes", join(p.modes), "-owned", join(p.owned)}
	var code int
	if elevated() {
		code = elevatedSetup(args[1:])
	} else if code, err = runElevated(args); err != nil {
		return err
	}
	if b, _ := os.ReadFile(log); len(b) > 0 {
		os.Stderr.Write(b)
	}
	if code != 0 {
		return fmt.Errorf("driver setup failed (exit %d)", code)
	}

	// The monitors come up attached, extending the desktop; vfb attaches
	// one only while it uses it, so detach the ones setup attached. A
	// session with no desktop (ssh, a service) sees no displays at all, so
	// it cannot see or detach them.
	desktop := false
	for _, d := range displays() {
		desktop = desktop || d.attached
	}
	if !desktop {
		fmt.Fprintln(os.Stderr, "vfb: this session has no desktop, so it cannot detach the monitors the driver "+
			"attached; in the desktop session, vfb list shows them and vfb detach N detaches one")
		return nil
	}
	end := time.Now().Add(60 * time.Second)
	for len(virtual(defaultMatch)) < p.count {
		// Windows may have cloned them onto the user's display or left them off.
		wakeTargets(defaultMatch, p.count-len(virtual(defaultMatch)))
		if len(virtual(defaultMatch)) >= p.count {
			break
		}
		if time.Now().After(end) {
			return fmt.Errorf("the driver's monitors did not appear (%d of %d); vfb must run in the "+
				"interactive desktop session", len(virtual(defaultMatch)), p.count)
		}
		time.Sleep(500 * time.Millisecond)
	}
	time.Sleep(time.Second) // let Windows finish attaching them
	for _, d := range virtual(defaultMatch) {
		if d.attached && !before[d.number] && !claimed(d) {
			detach(d.name)
		}
	}
	return nil
}

// elevatedSetup is the administrator half: it runs setup.ps1.
func elevatedSetup(args []string) int {
	var log string
	var ps []string
	var modes, own string
	for i := 0; i < len(args); i++ {
		switch args[i] {
		case "-elevated":
			i++
			log = args[i]
		case "-count":
			i++
			ps = append(ps, "-Count", args[i])
		case "-modes":
			i++
			modes = args[i]
		case "-owned":
			i++
			own = args[i]
		}
	}
	out, err := os.Create(log)
	if err != nil {
		return 1
	}
	defer out.Close()
	dir, err := os.MkdirTemp("", "vfb-setup-")
	if err != nil {
		fmt.Fprintln(out, err)
		return 1
	}
	defer os.RemoveAll(dir)
	script := filepath.Join(dir, "setup.ps1")
	if err := os.WriteFile(script, setupScript, 0o600); err != nil {
		fmt.Fprintln(out, err)
		return 1
	}
	ps = append(ps, "-Url", vddURL, "-Sha256", vddSHA256, "-Work", dir,
		"-Modes", modes, "-Owned", own, "-OwnedFile", ownedFile)
	// Windows PowerShell by full path (this runs as administrator), and
	// without PSModulePath: run from PowerShell 7, it inherits 7's, and then
	// cannot load its own built-in modules (Get-FileHash, Expand-Archive).
	// A 32-bit vfb on 64-bit Windows reaches the 64-bit one through
	// Sysnative: System32 would give it the 32-bit one, and SetupAPI does
	// not install devices from a 32-bit process there (ERROR_IN_WOW64).
	exe := filepath.Join(os.Getenv("SystemRoot"), `Sysnative\WindowsPowerShell\v1.0\powershell.exe`)
	if _, err := os.Stat(exe); err != nil {
		exe = filepath.Join(os.Getenv("SystemRoot"), `System32\WindowsPowerShell\v1.0\powershell.exe`)
	}
	cmd := exec.Command(exe, append([]string{"-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
		"-File", script}, ps...)...)
	for _, e := range os.Environ() {
		if !strings.HasPrefix(strings.ToUpper(e), "PSMODULEPATH=") {
			cmd.Env = append(cmd.Env, e)
		}
	}
	cmd.Stdout, cmd.Stderr = out, out
	if err := cmd.Run(); err != nil {
		fmt.Fprintln(out, "vfb setup:", err)
		return 1
	}
	return 0
}

func setupCmd(args []string) {
	if len(args) > 0 && args[0] == "-elevated" {
		os.Exit(elevatedSetup(args))
	}
	count := defaultPool
	quiet := false
	var extra []mode
	for i := 0; i < len(args); i++ {
		next := func() string {
			if i+1 >= len(args) {
				usage()
			}
			i++
			return args[i]
		}
		switch args[i] {
		case "-count":
			n, err := strconv.Atoi(next())
			if err != nil || n < 1 {
				die(2, "-count takes a number of monitors")
			}
			count = n
		case "-mode":
			m, ok := parseMode(next())
			if !ok {
				die(2, "-mode takes WxH or WxH@HZ")
			}
			extra = append(extra, m)
		case "-ifneeded":
			quiet = true // npm's postinstall: say nothing when there is nothing to do
		default:
			usage()
		}
	}
	if err := setup(count, extra, quiet); err != nil {
		die(1, "%v", err)
	}
}

// autoSetup runs setup for a vfb that needs it, unless VFB_NO_SETUP is set.
func autoSetup(count int, extra []mode) bool {
	if v := os.Getenv("VFB_NO_SETUP"); v != "" && v != "0" {
		return false
	}
	if err := setup(count, extra, true); err != nil {
		fmt.Fprintf(os.Stderr, "vfb: %v\n", err)
		return false
	}
	return true
}
