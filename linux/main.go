//go:build linux

// vfb for Linux: Xvfb with vfb's command line, so one command line starts a
// virtual display on Linux, macOS and Windows.
//
//	vfb [:N] [-displayfd FD] [-screen 0 WxH[xD]] [-refresh HZ]
//	    [-report geometry] [-eofexit] [-noparentwatch] [Xvfb flags]
//
// vfb starts Xvfb (VFB_XVFB, else Xvfb on PATH) with every Xvfb flag it was
// given, waits until Xvfb reports its display number, and reports it the way
// the other vfbs do. The options only vfb has are handled here and not passed
// on: -report, -eofexit, -noparentwatch, -refresh (Xvfb has no refresh rate)
// and the macOS and Windows options (-scale, -gamut, -name, -match), which
// are accepted and ignored so one command line works everywhere.
//
// With -report geometry the line is "N 0 0 W H 1": an X screen is its own
// desktop at the origin, and X has no backing scale.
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
	fmt.Fprintln(os.Stderr, "usage: vfb [:N] [-displayfd FD] [-screen 0 WxH[xD]] [-refresh HZ]\n           [-report geometry] [-eofexit] [-noparentwatch] [Xvfb flags]")
	os.Exit(2)
}

// Options vfb has and Xvfb does not, and how many values each takes: dropped.
var ours = map[string]int{
	"-refresh": 1, "-scale": 1, "-gamut": 1, "-name": 1, "-match": 1,
}

// Xvfb options that take a value, so that value is not read as an option.
var xvfbValue = map[string]int{
	"-nolisten": 1, "-listen": 1, "-extension": 1, "+extension": 1, "-fp": 1, "-dpi": 1,
	"-fbdir": 1, "-shmem": 0, "-auth": 1, "-pixdepths": -1, "-depth": 1, "-cc": 1,
	"-fakescreenfps": 1, "-co": 1, "-s": 1, "-t": 1, "-f": 1, "-to": 1, "-maxclients": 1,
	"-linebias": 1, "-blackpixel": 1, "-whitepixel": 1, "-seat": 1, "-logfile": 1, "-verbose": 1,
	"-ld": 1, "-lf": 1, "-ls": 1, "-x": 1, "-dumbSched": 0, "-schedInterval": 1, "-a": 1,
	"-render": 1, "-p": 1, "-c": 0, "-r": 0,
}

// Xvfb's path: VFB_XVFB, else Xvfb on PATH.
func xvfbPath() string {
	if p := os.Getenv("VFB_XVFB"); p != "" {
		return p
	}
	p, err := exec.LookPath("Xvfb")
	if err != nil {
		die(1, "Xvfb not found on PATH (install it, e.g. apt install xvfb, or set VFB_XVFB)")
	}
	return p
}

func main() {
	// PR_SET_PDEATHSIG belongs to the thread that starts the child, so start
	// Xvfb from the main thread, which lives as long as the process.
	runtime.LockOSThread()

	args := os.Args[1:]
	displayfd := 1
	geometry, eofexit, parentwatch := false, false, true
	width, height := 1920, 1080
	hasScreen := false
	var pass []string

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
		case a == "-displayfd":
			fd, err := strconv.Atoi(next())
			if err != nil || fd < 0 {
				die(2, "-displayfd takes a file descriptor")
			}
			displayfd = fd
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
		case a == "-screen":
			scr, g := next(), next()
			if scr == "0" {
				d := strings.Split(strings.ToLower(g), "x")
				w, e1 := 0, error(nil)
				h, e2 := 0, error(nil)
				if len(d) >= 2 {
					w, e1 = strconv.Atoi(d[0])
					h, e2 = strconv.Atoi(d[1])
				}
				if len(d) < 2 || e1 != nil || e2 != nil || w <= 0 || h <= 0 {
					die(2, "bad -screen geometry (want WxH or WxHxD)")
				}
				width, height, hasScreen = w, h, true
				if len(d) == 2 {
					g += "x24" // Xvfb's own default depth is 24 too; say it
				}
			}
			pass = append(pass, a, scr, g)
		default:
			if n, ok := ours[a]; ok {
				for ; n > 0; n-- {
					next()
				}
				continue
			}
			pass = append(pass, a)
			n := xvfbValue[a]
			if n < 0 { // takes values up to the next option
				for i+1 < len(args) && !strings.HasPrefix(args[i+1], "-") && !strings.HasPrefix(args[i+1], "+") {
					pass = append(pass, next())
				}
			}
			for ; n > 0; n-- {
				pass = append(pass, next())
			}
		}
	}
	if !hasScreen {
		pass = append(pass, "-screen", "0", defaultScreen)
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
			line := n + "\n"
			if geometry {
				line = fmt.Sprintf("%s 0 0 %d %d 1\n", n, width, height)
			}
			if _, err := io.WriteString(out, line); err != nil {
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
