//go:build windows

package main

// The modes `vfb setup` gives the driver, most wanted first. The driver
// offers only the modes in its settings, and changing them restarts it
// (dropping every open display), so setup lists up front the screen sizes
// real devices report, in device pixels (CSS size x devicePixelRatio), ranked
// by how often the fingerprint corpus reports them on Windows, macOS and
// Linux together (the first 76, sizes within 2 pixels merged, cover 99%), at 60 Hz, plus the common
// high-refresh monitors, plus Xvfb's default 1280x1024 and 640x480.
//
// The driver fails every monitor (STATUS_NOT_SUPPORTED from
// IddCxMonitorArrival) once it would offer more than maxModes modes, and it
// offers each listed mode plus each listed size at every global refresh
// rate, so setup lists each mode once and no global rates, and keeps
// modeReserve of the modes free for sizes a vfb asks for later.
var baseModes = []mode{
	{1920, 1080, 60}, {2560, 1440, 60}, {3840, 2160, 60}, {3024, 1964, 60}, {2880, 1800, 60}, {1920, 1200, 60},
	{3360, 2100, 60}, {3440, 1440, 60}, {1366, 768, 60}, {2940, 1912, 60}, {1680, 1050, 60}, {3456, 2234, 60},
	{1024, 768, 60}, {1280, 720, 60}, {1280, 800, 60}, {5120, 2880, 60}, {2560, 1600, 60}, {2100, 1312, 60},
	{3420, 2214, 60}, {3584, 2240, 60}, {2048, 1152, 60}, {2560, 1080, 60}, {1440, 900, 60}, {7680, 4320, 60},
	{3600, 2338, 60}, {1600, 900, 60}, {3840, 2400, 60}, {5120, 1440, 60}, {3420, 2224, 60}, {3200, 1800, 60},
	{4112, 2658, 60}, {2400, 1600, 60}, {3072, 1920, 60}, {4800, 2700, 60}, {2880, 1620, 60}, {6016, 3384, 60},
	{4096, 2160, 60}, {2880, 1920, 60}, {3840, 1600, 60}, {2100, 1181, 60}, {1920, 1080, 75}, {1920, 1080, 120},
	{1920, 1080, 144}, {1920, 1080, 165}, {1920, 1080, 240}, {2560, 1440, 75}, {2560, 1440, 120}, {2560, 1440, 144},
	{2560, 1440, 165}, {2560, 1440, 240}, {3440, 1440, 100}, {3440, 1440, 144}, {3840, 2160, 120}, {3840, 2160, 144},
	{1920, 1200, 120}, {1920, 1200, 144}, {3240, 2025, 60}, {2992, 1934, 60}, {5120, 2160, 60}, {2040, 1148, 60},
	{2241, 1401, 60}, {1920, 937, 60}, {3708, 1928, 60}, {2496, 1404, 60}, {2816, 1760, 60}, {3784, 1584, 60},
	{4608, 2592, 60}, {2268, 1418, 60}, {4096, 2304, 60}, {4224, 2376, 60}, {1280, 1200, 60}, {1152, 864, 60},
	{1280, 1024, 60}, {1360, 768, 60}, {2112, 1188, 60}, {1708, 960, 60}, {3201, 2001, 60}, {3840, 2486, 60},
	{5632, 3168, 60}, {2732, 1536, 60}, {4416, 2484, 60}, {2560, 1664, 60}, {3024, 1890, 60}, {3960, 2572, 60},
	{4480, 2520, 60}, {4096, 2560, 60}, {2048, 1332, 60}, {2304, 1296, 60}, {2294, 1490, 60}, {1336, 600, 60},
	{2295, 1434, 60}, {6720, 3780, 60}, {640, 480, 60},
}

const (
	maxModes    = 100
	modeReserve = 8
)
