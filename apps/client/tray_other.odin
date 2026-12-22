#+build !windows
package main

// Outside Windows there is no Shell_NotifyIcon; the window minimizes to the taskbar and
// Linux gets a desktop notification through notify-send when it is available.

import "core:os"
import rl "vendor:raylib"

@(private = "file")
tray_hidden: bool

tray_init :: proc() {}
tray_shutdown :: proc() {}

tray_minimize :: proc() {
	rl.MinimizeWindow()
	tray_hidden = true
}

tray_is_minimized :: proc() -> bool {
	return tray_hidden || rl.IsWindowMinimized()
}

tray_tick :: proc() {
	if tray_hidden && !rl.IsWindowMinimized() do tray_hidden = false
}

tray_notify :: proc(title, body: string) {
	when ODIN_OS == .Linux {
		_, _ = os.process_start({command = {"/usr/bin/notify-send", "-a", "Soldat Reloaded", title, body}})
	}
}
