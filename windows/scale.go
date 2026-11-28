//go:build windows

package main

// Per-monitor display scaling ("Scale" in Settings > Display), set the way
// Settings sets it: DisplayConfigSetDeviceInfo with the undocumented
// DISPLAYCONFIG_DEVICE_INFO_SET_DPI_SCALE (-4). Windows keeps the scale per
// monitor as a step relative to the one it recommends for that monitor, so
// vfb reads the recommended step first (GET_DPI_SCALE, -3). No admin rights
// are needed; the setting persists per monitor, so vfb sets it every run.

import (
	"fmt"
	"math"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

var (
	procGetDisplayConfigBufferSizes = user32.NewProc("GetDisplayConfigBufferSizes")
	procQueryDisplayConfig          = user32.NewProc("QueryDisplayConfig")
	procDisplayConfigGetDeviceInfo  = user32.NewProc("DisplayConfigGetDeviceInfo")
	procDisplayConfigSetDeviceInfo  = user32.NewProc("DisplayConfigSetDeviceInfo")
	procSetDisplayConfig            = user32.NewProc("SetDisplayConfig")
)

// The scales Windows offers, in percent, in its own order.
var scaleSteps = []int{100, 125, 150, 175, 200, 225, 250, 300, 350, 400, 450, 500}

const (
	qdcAllPaths        = 1
	qdcOnlyActivePaths = 2
	infoGetSourceName  = 1
	infoGetTargetName  = 2
	infoGetDPIScale    = -3
	infoSetDPIScale    = -4
)

type luid struct {
	Low  uint32
	High int32
}

type dcHeader struct {
	Type    int32
	Size    uint32
	Adapter luid
	ID      uint32
}

// DISPLAYCONFIG_PATH_INFO, 72 bytes.
type pathInfo struct {
	SrcAdapter      luid
	SrcID           uint32
	SrcModeIdx      uint32
	SrcFlags        uint32
	TgtAdapter      luid
	TgtID           uint32
	TgtModeIdx      uint32
	OutputTech      uint32
	Rotation        uint32
	Scaling         uint32
	RefreshNum      uint32
	RefreshDen      uint32
	ScanLine        uint32
	TargetAvailable int32
	TgtFlags        uint32
	Flags           uint32
}

type modeInfo [64]byte // DISPLAYCONFIG_MODE_INFO; only its count matters here

type sourceName struct {
	Hdr  dcHeader
	Name [32]uint16
}

type targetName struct {
	Hdr      dcHeader
	Flags    uint32
	Tech     uint32
	Mfg      uint16
	Product  uint16
	Conn     uint32
	Friendly [64]uint16
	Device   [128]uint16 // \\?\DISPLAY#MTT1337#...
}

type dpiGet struct {
	Hdr           dcHeader
	Min, Cur, Max int32
}

type dpiSet struct {
	Hdr dcHeader
	Rel int32
}

// queryConfig reads the display paths (and their modes) Windows knows.
func queryConfig(flags uintptr) ([]pathInfo, []modeInfo, error) {
	for try := 0; try < 3; try++ {
		var np, nm uint32
		if r, _, _ := procGetDisplayConfigBufferSizes.Call(flags, uintptr(unsafe.Pointer(&np)),
			uintptr(unsafe.Pointer(&nm))); r != 0 {
			return nil, nil, fmt.Errorf("GetDisplayConfigBufferSizes = %d", r)
		}
		paths := make([]pathInfo, np+1)
		ms := make([]modeInfo, nm+1)
		r, _, _ := procQueryDisplayConfig.Call(flags, uintptr(unsafe.Pointer(&np)),
			uintptr(unsafe.Pointer(&paths[0])), uintptr(unsafe.Pointer(&nm)), uintptr(unsafe.Pointer(&ms[0])), 0)
		if r == 122 { // ERROR_INSUFFICIENT_BUFFER: the topology changed in between
			continue
		}
		if r != 0 {
			return nil, nil, fmt.Errorf("QueryDisplayConfig = %d", r)
		}
		return paths[:np], ms[:nm], nil
	}
	return nil, nil, fmt.Errorf("the display topology kept changing")
}

func pathSource(p pathInfo) string {
	sn := sourceName{Hdr: dcHeader{Type: infoGetSourceName, Size: uint32(unsafe.Sizeof(sourceName{})),
		Adapter: p.SrcAdapter, ID: p.SrcID}}
	if r, _, _ := procDisplayConfigGetDeviceInfo.Call(uintptr(unsafe.Pointer(&sn))); r != 0 {
		return ""
	}
	return syscall.UTF16ToString(sn.Name[:])
}

func pathTarget(p pathInfo) string {
	tn := targetName{Hdr: dcHeader{Type: infoGetTargetName, Size: uint32(unsafe.Sizeof(targetName{})),
		Adapter: p.TgtAdapter, ID: p.TgtID}}
	if r, _, _ := procDisplayConfigGetDeviceInfo.Call(uintptr(unsafe.Pointer(&tn))); r != 0 {
		return ""
	}
	return syscall.UTF16ToString(tn.Device[:])
}

// source finds the display-config source of an attached \\.\DISPLAYn.
func source(name string) (dcHeader, error) {
	paths, _, err := queryConfig(qdcOnlyActivePaths)
	if err != nil {
		return dcHeader{}, err
	}
	for _, p := range paths {
		if strings.EqualFold(pathSource(p), name) {
			return dcHeader{Adapter: p.SrcAdapter, ID: p.SrcID}, nil
		}
	}
	return dcHeader{}, fmt.Errorf("%s is not an active display path", name)
}

// unclone takes the driver's monitors out of any clone group they share
// with another monitor: after the driver restarts, Windows can show them as
// copies of the user's own display, which also drops that display to a mode
// all of them share. The layout is saved, so the next restart keeps it.
func unclone(match string) {
	active, ms, err := queryConfig(qdcOnlyActivePaths)
	if err != nil {
		return
	}
	type id struct {
		a luid
		n uint32
	}
	ours := func(p pathInfo) bool {
		return strings.Contains(strings.ToUpper(pathTarget(p)), strings.ToUpper(match))
	}
	foreign := map[id]bool{} // sources showing a monitor that is not the driver's
	for _, p := range active {
		if !ours(p) {
			foreign[id{p.SrcAdapter, p.SrcID}] = true
		}
	}
	var keep []pathInfo
	for _, p := range active {
		if ours(p) && foreign[id{p.SrcAdapter, p.SrcID}] {
			continue
		}
		keep = append(keep, p)
	}
	if len(keep) == len(active) || len(keep) == 0 {
		return
	}
	var mp uintptr
	if len(ms) > 0 {
		mp = uintptr(unsafe.Pointer(&ms[0]))
	}
	// SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_SAVE_TO_DATABASE | SDC_ALLOW_CHANGES
	procSetDisplayConfig.Call(uintptr(len(keep)), uintptr(unsafe.Pointer(&keep[0])),
		uintptr(len(ms)), mp, 0x80|0x20|0x200|0x400)
}

// wakeTargets turns on up to n of the driver's monitors that Windows left
// off, and turns them off again, which leaves each a detached display that
// lists its monitor. After the driver restarts, Windows restores the
// topology it saved for that set of monitors, which can leave the new ones
// off with no display listing them (or clone them onto one display), so
// vfb would see no monitor to use. It says whether it woke any.
func wakeTargets(match string, n int) bool {
	unclone(match)
	active, ms, err := queryConfig(qdcOnlyActivePaths)
	if err != nil {
		return false
	}
	all, _, err := queryConfig(qdcAllPaths)
	if err != nil {
		return false
	}
	type id struct {
		a luid
		n uint32
	}
	srcUsed, tgtUsed := map[id]bool{}, map[id]bool{}
	for _, p := range active {
		srcUsed[id{p.SrcAdapter, p.SrcID}] = true
		tgtUsed[id{p.TgtAdapter, p.TgtID}] = true
	}
	paths := append([]pathInfo{}, active...)
	var woke []string
	for _, p := range all {
		if len(woke) == n {
			break
		}
		s, t := id{p.SrcAdapter, p.SrcID}, id{p.TgtAdapter, p.TgtID}
		if p.TargetAvailable == 0 || srcUsed[s] || tgtUsed[t] ||
			!strings.Contains(strings.ToUpper(pathTarget(p)), strings.ToUpper(match)) {
			continue
		}
		srcUsed[s], tgtUsed[t] = true, true
		p.Flags |= 1 // DISPLAYCONFIG_PATH_ACTIVE
		p.SrcModeIdx, p.TgtModeIdx = 0xffffffff, 0xffffffff
		paths = append(paths, p)
		woke = append(woke, pathSource(p))
	}
	if len(woke) == 0 {
		return false
	}
	var mp uintptr
	if len(ms) > 0 {
		mp = uintptr(unsafe.Pointer(&ms[0]))
	}
	// SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES
	if r, _, _ := procSetDisplayConfig.Call(uintptr(len(paths)), uintptr(unsafe.Pointer(&paths[0])),
		uintptr(len(ms)), mp, 0x80|0x20|0x400); r != 0 {
		return false
	}
	for _, name := range woke {
		detach(name)
	}
	return true
}

// scaleRange is the step Windows recommends for the source and the largest
// it allows (which falls with the resolution), as indexes into scaleSteps.
func scaleRange(src dcHeader) (rec, max int, err error) {
	g := dpiGet{Hdr: src}
	g.Hdr.Type, g.Hdr.Size = infoGetDPIScale, uint32(unsafe.Sizeof(g))
	if r, _, _ := procDisplayConfigGetDeviceInfo.Call(uintptr(unsafe.Pointer(&g))); r != 0 {
		return 0, 0, fmt.Errorf("reading the display's scale = %d", r)
	}
	rec = int(-g.Min)
	max = rec + int(g.Max)
	if rec < 0 || rec >= len(scaleSteps) {
		return 0, 0, fmt.Errorf("Windows recommends scale step %d, outside the steps vfb knows", rec)
	}
	if max >= len(scaleSteps) {
		max = len(scaleSteps) - 1
	}
	return rec, max, nil
}

func percent(s float64) int { return int(math.Round(s * 100)) }

func scaleList(max int) string {
	var s []string
	for _, p := range scaleSteps[:max+1] {
		s = append(s, strconv.FormatFloat(float64(p)/100, 'f', -1, 64))
	}
	return strings.Join(s, ", ")
}

// setScale gives an attached display a scale (1 = 100%, 1.25, ... 5) and
// waits until Windows reports it.
func setScale(d display, scale float64, x, y int32) error {
	want := -1
	for i, p := range scaleSteps {
		if p == percent(scale) {
			want = i
		}
	}
	if want < 0 {
		return fmt.Errorf("Windows has no %s scale (it has %s)", fmtScale(scale), scaleList(len(scaleSteps)-1))
	}
	src, err := source(d.name)
	if err != nil {
		return err
	}
	rec, max, err := scaleRange(src)
	if err != nil {
		return err
	}
	if want > max {
		return fmt.Errorf("Windows allows at most scale %s on %dx%d (allowed: %s)",
			fmtScale(float64(scaleSteps[max])/100), d.current.PelsWidth, d.current.PelsHeight, scaleList(max))
	}
	if percent(scaleAt(x, y)) != scaleSteps[want] {
		s := dpiSet{Hdr: src, Rel: int32(want - rec)}
		s.Hdr.Type, s.Hdr.Size = infoSetDPIScale, uint32(unsafe.Sizeof(s))
		if r, _, _ := procDisplayConfigSetDeviceInfo.Call(uintptr(unsafe.Pointer(&s))); r != 0 {
			return fmt.Errorf("setting the display's scale = %d", r)
		}
	}
	for end := time.Now().Add(readyTimeout); percent(scaleAt(x, y)) != scaleSteps[want]; {
		if time.Now().After(end) {
			return fmt.Errorf("%s still at scale %s after %s, want %s", d.name, fmtScale(scaleAt(x, y)),
				readyTimeout, fmtScale(scale))
		}
		time.Sleep(50 * time.Millisecond)
	}
	return nil
}

func fmtScale(s float64) string { return strconv.FormatFloat(s, 'f', -1, 64) }
