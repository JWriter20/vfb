package main

// Xvfb's command line, as `Xvfb -help` lists it (xorg-server 21), so vfb
// knows how many values each option takes. The same file is in linux/ and
// windows/ (CI checks they match); macos/vfb.m has the same table in C.
//
// On Linux every option here goes to Xvfb. On macOS and Windows the options
// vfb maps (see each main) do something there; the rest are about the X
// protocol itself (clients, extensions, fonts, input, XDMCP), which those
// systems have no counterpart for, and are accepted and ignored so one
// command line works everywhere.

import (
	"strconv"
	"strings"
)

// xopt is how many values an option takes: n always, then up to opt more
// while the next argument is not an option (and, if numeric, is a number).
type xopt struct {
	n, opt  int
	numeric bool
}

var xvfbOpts = map[string]xopt{
	// no value
	"-ac": {}, "-br": {}, "-wr": {}, "+bs": {}, "-bs": {}, "-c": {}, "-r": {}, "r": {},
	"+byteswappedclients": {}, "-byteswappedclients": {}, "-nocursor": {}, "-core": {},
	"-dpms": {}, "+iglx": {}, "-iglx": {}, "-nolock": {}, "-noreset": {}, "-reset": {},
	"-pn": {}, "-nopn": {}, "-retro": {}, "-tst": {}, "v": {}, "-v": {}, "+xinerama": {},
	"-xinerama": {}, "-dumbSched": {}, "-sigstop": {}, "-broadcast": {}, "-once": {},
	"-shmem": {}, "-quiet": {}, "+render": {}, "-keeptty": {}, "-novtswitch": {}, "-sharevts": {},
	// optional values
	"c": {opt: 1, numeric: true}, "-terminate": {opt: 1, numeric: true},
	"-verbose": {opt: 1, numeric: true}, "-logverbose": {opt: 1, numeric: true},
	"-background": {opt: 1}, "-multicast": {opt: 2},
	"+accessx": {opt: 4, numeric: true}, "-accessx": {opt: 4, numeric: true},
	"-pixdepths": {n: 1, opt: 7, numeric: true},
	// one value
	"-a": {n: 1}, "-audit": {n: 1}, "-auth": {n: 1}, "-cc": {n: 1}, "-deferglyphs": {n: 1},
	"-dpi": {n: 1}, "-f": {n: 1}, "-fakescreenfps": {n: 1}, "-fp": {n: 1}, "-ld": {n: 1},
	"-lf": {n: 1}, "-ls": {n: 1}, "-maxclients": {n: 1}, "-nolisten": {n: 1}, "-listen": {n: 1},
	"-p": {n: 1}, "-render": {n: 1}, "-s": {n: 1}, "-seat": {n: 1}, "-t": {n: 1},
	"-maxbigreqsize": {n: 1}, "-schedInterval": {n: 1}, "+extension": {n: 1}, "-extension": {n: 1},
	"-query": {n: 1}, "-indirect": {n: 1}, "-port": {n: 1}, "-from": {n: 1}, "-class": {n: 1},
	"-cookie": {n: 1}, "-displayID": {n: 1}, "-ardelay": {n: 1}, "-arinterval": {n: 1},
	"-linebias": {n: 1}, "-blackpixel": {n: 1}, "-whitepixel": {n: 1}, "-fbdir": {n: 1},
	"-depth": {n: 1}, "-co": {n: 1}, "-to": {n: 1}, "-x": {n: 1}, "-logfile": {n: 1},
	"-xkbdir": {n: 1}, "-xkbmap": {n: 1}, "-displayfd": {n: 1},
	// two values
	"-screen": {n: 2},
}

// xvfbArity says how many of args[i+1:] belong to option args[i], or false
// if args[i] is not an Xvfb option. ttyXX (started from init) takes none.
func xvfbArity(args []string, i int) (int, bool) {
	a := args[i]
	o, ok := xvfbOpts[a]
	if !ok {
		return 0, strings.HasPrefix(a, "tty")
	}
	n := o.n
	if i+n >= len(args) {
		return n, true // the caller reports the missing value
	}
	for k := 0; k < o.opt && i+n+1 < len(args); k++ {
		v := args[i+n+1]
		if v == "" || v[0] == '-' || v[0] == '+' || v[0] == ':' {
			break
		}
		if _, err := strconv.ParseFloat(v, 64); o.numeric && err != nil {
			break
		}
		n++
	}
	return n, true
}

// screenGeometry parses Xvfb's WxH[xD].
func screenGeometry(g string) (w, h, d int, ok bool) {
	p := strings.Split(strings.ToLower(g), "x")
	if len(p) < 2 || len(p) > 3 {
		return 0, 0, 0, false
	}
	var err [3]error
	w, err[0] = strconv.Atoi(p[0])
	h, err[1] = strconv.Atoi(p[1])
	if len(p) == 3 {
		d, err[2] = strconv.Atoi(p[2])
	}
	if err[0] != nil || err[1] != nil || err[2] != nil || w <= 0 || h <= 0 || d < 0 {
		return 0, 0, 0, false
	}
	return w, h, d, true
}
