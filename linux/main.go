//go:build linux

// vfb for Linux: Xvfb with vfb's command line, so one command line starts a
// virtual display on Linux, macOS and Windows.
//
//	vfb [:N] [-screen S WxH[xD]]... [-refresh HZ] [-displayfd FD]
//	    [-report geometry] [-eofexit] [-noparentwatch] [any Xvfb option]
//
// vfb starts Xvfb (VFB_XVFB, else Xvfb on PATH) with every Xvfb option it was
// given (xvfbopts.go knows them all), waits until Xvfb reports its display
// number, and reports it the way the other vfbs do. The options only vfb has
// are handled here: -refresh becomes Xvfb's -fakescreenfps, and the macOS and
// Windows ones (-scale, -gamut, -name, -match) are accepted and dropped so
// one command line works everywhere.
//
// vfb prints its screens on one line, "N N.1 ...", the DISPLAY of each (one
// "N" with +xinerama, which joins them into one). With -report geometry it
// prints a line per screen, "N 0 0 W H 1" (screen 0) and "N.S 0 0 W H 1":
// an X screen is its own desktop at the origin, and X has no backing scale.
// Under +xinerama the screens sit side by side on screen N, so each line is
// "N X 0 W H 1" with its offset.
//
// vfb stops Xvfb with SIGTERM, so Xvfb removes its lock file and socket, and
// exits with Xvfb: on SIGTERM, SIGINT or SIGHUP, when stdin closes
// (-eofexit), when the process that started vfb exits (unless
// -noparentwatch), or when Xvfb exits by itself. If vfb is killed, the kernel
// sends Xvfb SIGTERM (PR_SET_PDEATHSIG), so nothing outlives it.
package main

import (
	"bufio"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const defaultScreen = "1920x1080x24"

func die(code int, format string, a ...any) {
	fmt.Fprintf(os.Stderr, "vfb: "+format+"\n", a...)
	os.Exit(code)
}

func usage() {
	fmt.Fprintln(os.Stderr, "usage: vfb [:N] [-screen S WxH[xD]]... [-refresh HZ] [-displayfd FD]\n           [-report geometry] [-eofexit] [-noparentwatch] [any Xvfb option]")
	os.Exit(2)
}

// Options vfb has and Xvfb does not, and how many values each takes.
var ours = map[string]int{
	"-refresh": 1, "-scale": 1, "-gamut": 1, "-name": 1, "-match": 1,
	"-report": 1, "-eofexit": 0, "-noparentwatch": 0,
}

// installHint is the command that installs Xvfb on this distribution.
func installHint() string {
	b, _ := os.ReadFile("/etc/os-release")
	ids := ""
	for _, l := range strings.Split(string(b), "\n") {
		if k, v, ok := strings.Cut(l, "="); ok && (k == "ID" || k == "ID_LIKE") {
			ids += " " + strings.Trim(v, `"'`)
		}
	}
	for _, h := range []struct{ id, cmd string }{
		{"debian", "sudo apt install xvfb"}, {"ubuntu", "sudo apt install xvfb"},
		{"fedora", "sudo dnf install xorg-x11-server-Xvfb"}, {"rhel", "sudo dnf install xorg-x11-server-Xvfb"},
		{"arch", "sudo pacman -S xorg-server-xvfb"}, {"alpine", "sudo apk add xvfb"},
		{"suse", "sudo zypper install xorg-x11-server-Xvfb"}, {"nixos", "nix-env -iA nixos.xvfb"},
	} {
		for _, id := range strings.Fields(ids) {
			if id == h.id || strings.HasPrefix(id, h.id) {
				return h.cmd
			}
		}
	}
	return "install your distribution's Xvfb package"
}

// Xvfb's path: VFB_XVFB, else Xvfb on PATH.
func xvfbPath() string {
	if p := os.Getenv("VFB_XVFB"); p != "" {
		return p
	}
	p, err := exec.LookPath("Xvfb")
	if err != nil {
		die(1, "Xvfb is not installed (%s), or set VFB_XVFB to its path", installHint())
	}
	return p
}

func main() {
	// PR_SET_PDEATHSIG belongs to the thread that starts the child, so start
	// Xvfb from the main thread, which lives as long as the process.
	runtime.LockOSThread()

	args := os.Args[1:]
	displayfd := 1
	geometry, eofexit, parentwatch, xinerama := false, false, true, false
	refresh, fakefps := "", false
	type scr struct{ n, w, h int }
	var screens []scr
	var pass, ignored []string

	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "-h" || a == "-help" || a == "--help" {
			usage()
		}
		if a == "-I" { // Xvfb ignores everything after it; so does vfb
			ignored = args[i:] // goes last, after what vfb adds
			break
		}
		n, isX := xvfbArity(args, i)
		if !isX {
			var ok bool
			if n, ok = ours[a]; !ok {
				if len(a) > 1 && a[0] == ':' {
					pass = append(pass, a)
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
		case "-displayfd":
			fd, err := strconv.Atoi(v[0])
			if err != nil || fd < 0 {
				die(2, "-displayfd takes a file descriptor")
			}
			displayfd = fd
			continue
		case "-report":
			if v[0] != "geometry" {
				die(2, "-report takes 'geometry'")
			}
			geometry = true
		case "-eofexit":
			eofexit = true
		case "-noparentwatch":
			parentwatch = false
		case "-refresh":
			if f, err := strconv.ParseFloat(v[0], 64); err != nil || f <= 0 {
				die(2, "-refresh must be a positive number")
			}
			refresh = v[0]
		case "-screen":
			sn, err := strconv.Atoi(v[0])
			w, h, d, ok := screenGeometry(v[1])
			if err != nil || sn < 0 {
				die(2, "bad screen number %q", v[0])
			}
			if !ok {
				die(2, "bad -screen geometry %q (want WxH or WxHxD)", v[1])
			}
			g := v[1]
			if d == 0 {
				g += "x24" // Xvfb's own default depth is 24 too; say it
			}
			screens = append(screens, scr{sn, w, h})
			pass = append(pass, a, v[0], g)
			continue
		}
		if !isX {
			continue // vfb's own
		}
		switch a {
		case "-fakescreenfps":
			fakefps = true
		case "+xinerama":
			xinerama = true
		case "-xinerama":
			xinerama = false
		}
		pass = append(pass, a)
		pass = append(pass, v...)
	}
	if refresh != "" && !fakefps {
		pass = append(pass, "-fakescreenfps", refresh)
	}
	has0 := false
	for _, s := range screens {
		has0 = has0 || s.n == 0
	}
	if !has0 {
		w, h, _, _ := screenGeometry(defaultScreen)
		screens = append(screens, scr{0, w, h})
		pass = append(pass, "-screen", "0", defaultScreen)
	}
	pass = append(pass, ignored...)
	sort.Slice(screens, func(i, j int) bool { return screens[i].n < screens[j].n })
	report := func(n string) string {
		var names, lines []string
		x := 0
		for _, s := range screens {
			name := n
			if !xinerama && s.n != 0 {
				name = n + "." + strconv.Itoa(s.n)
			}
			if !xinerama || s.n == 0 {
				names = append(names, name)
			}
			if xinerama {
				lines = append(lines, fmt.Sprintf("%s %d 0 %d %d 1", n, x, s.w, s.h))
				x += s.w
			} else {
				lines = append(lines, fmt.Sprintf("%s 0 0 %d %d 1", name, s.w, s.h))
			}
		}
		if geometry {
			return strings.Join(lines, "\n") + "\n"
		}
		return strings.Join(names, " ") + "\n"
	}
	if os.Getenv("VFB_DRYRUN") != "" {
		fmt.Printf("Xvfb %s\n", strings.Join(pass, " "))
		for _, s := range screens {
			fmt.Printf("screen %d %dx%d\n", s.n, s.w, s.h)
		}
		fmt.Print(report("N"))
		return
	}

	out := os.NewFile(uintptr(displayfd), "displayfd")
	if out == nil {
		die(2, "-displayfd %d is not open", displayfd)
	}

	// Xvfb writes its display number to the write end of this pipe once it
	// accepts connections.
	r, w, err := os.Pipe()
	if err != nil {
		die(1, "pipe: %v", err)
	}
	xargs := append([]string{"-displayfd", "3"}, pass...)
	cmd := exec.Command(xvfbPath(), xargs...)
	cmd.Stdin = nil
	cmd.Stdout = os.Stderr // Xvfb's chatter is diagnostics, not our report
	cmd.Stderr = os.Stderr
	cmd.ExtraFiles = []*os.File{w}
	cmd.SysProcAttr = &syscall.SysProcAttr{Pdeathsig: syscall.SIGTERM, Setpgid: true}

	sigs := make(chan os.Signal, 4)
	signal.Notify(sigs, syscall.SIGTERM, syscall.SIGINT, syscall.SIGHUP)
	ppid := os.Getppid()

	if err := cmd.Start(); err != nil {
		die(1, "could not start Xvfb: %v", err)
	}
	w.Close()
	exited := make(chan int, 1)
	go func() {
		cmd.Wait()
		code := 1
		if st, ok := cmd.ProcessState.Sys().(syscall.WaitStatus); ok && st.Exited() {
			code = st.ExitStatus()
		}
		exited <- code
	}()

	stop := make(chan struct{}, 4)
	if eofexit {
		go func() {
			io.Copy(io.Discard, os.Stdin)
			stop <- struct{}{}
		}()
	}
	if parentwatch {
		if ppid == 1 {
			die(1, "the process that started vfb is already gone")
		}
		go func() {
			for os.Getppid() == ppid {
				time.Sleep(200 * time.Millisecond)
			}
			stop <- struct{}{}
		}()
	}

	number := make(chan string, 1)
	go func() {
		line, err := bufio.NewReader(r).ReadString('\n')
		if err != nil {
			line = ""
		}
		number <- strings.TrimSpace(line)
	}()

	// shutdown stops Xvfb and exits with code once Xvfb is gone. Xvfb removes
	// its lock and socket on SIGTERM; one that does not stop in 5 s is killed.
	shutdown := func(code int) {
		cmd.Process.Signal(syscall.SIGTERM)
		select {
		case <-exited:
		case <-time.After(5 * time.Second):
			cmd.Process.Kill()
			<-exited
		}
		os.Exit(code)
	}

	reported := false
	for {
		select {
		case n := <-number:
			if n == "" {
				continue // Xvfb exited before it was up; exited says how
			}
			if _, err := strconv.Atoi(n); err != nil {
				die(1, "Xvfb reported %q as its display number", n)
			}
			if _, err := io.WriteString(out, report(n)); err != nil {
				shutdown(1)
			}
			if displayfd != 1 && displayfd != 2 {
				out.Close()
			}
			reported = true
		case code := <-exited:
			if !reported {
				die(1, "Xvfb exited with status %d before its display was up", code)
			}
			os.Exit(code)
		case <-sigs:
			shutdown(0)
		case <-stop:
			shutdown(0)
		}
	}
}
