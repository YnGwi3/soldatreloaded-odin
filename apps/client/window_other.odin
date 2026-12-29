#+build !windows
#+build !linux
package main

// Outside Windows and Linux: raylib's own restore and focus; the widget's drag is the
// client's SetWindowPosition drag, and there is no sway or Hyprland to move a window for.
// (macOS is not a release target; this keeps the tree building.)

import rl "vendor:raylib"

window_drag_move :: proc(pos: [2]i32) {
	rl.SetWindowPosition(pos.x, pos.y)
}

window_position_now :: proc(fallback: [2]i32) -> [2]i32 {
	at := rl.GetWindowPosition()
	return {i32(at.x), i32(at.y)}
}

// The window's own answer, for the `-widgettest` drag trace in main.odin.
window_origin_probe :: proc() -> (pos: [2]i32, ok: bool) {
	return window_position_now({0, 0}), false
}

window_pointer :: proc(fallback: [2]i32) -> (pos: [2]f32, down: bool) {
	at := rl.GetWindowPosition()
	mouse := rl.GetMousePosition()
	return {at.x + mouse.x, at.y + mouse.y}, rl.IsMouseButtonDown(.LEFT)
}

window_move_os :: proc(pos: [2]i32) {}

window_apply_opacity :: proc(opacity: f32) {
	rl.SetWindowOpacity(opacity)
}

window_native_setup :: proc() {}

// No panel/bar reservation known here: the whole display is usable.
window_work_area :: proc(monitor: i32) -> (area: [4]i32, ok: bool) {
	at := rl.GetMonitorPosition(monitor)
	return {i32(at.x), i32(at.y), rl.GetMonitorWidth(monitor), rl.GetMonitorHeight(monitor)}, true
}

window_before_fullscreen :: proc() {}

window_desktop_tick :: proc(window: ^Window, purpose: Window_Purpose, dragging: bool, now: f64) {}

window_restore_raise :: proc() {
	if rl.IsWindowMinimized() do rl.RestoreWindow()
	rl.SetWindowFocused()
}
