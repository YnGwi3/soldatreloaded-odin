#+build windows
package main

// Windows window helpers: making the borderless window a real taskbar/Alt+Tab window,
// bringing it back for ACCEPT or a widget's OPEN, and the widget's drag. Windows honours
// SetWindowPosition, so the client drags the widget itself and opacity is raylib's
// (glfwSetWindowOpacity's layered window); raylib's RestoreWindow does nothing on a window
// that isn't resizable, so the window is restored and raised through the Win32 calls the
// old tray code used.

import win "core:sys/windows"

import rl "vendor:raylib"

// The window as a taskbar/Alt+Tab window. raylib's native Win32 backend makes a borderless
// window with WS_POPUP and no extended style, which Windows keeps off the taskbar: no
// taskbar icon, no Alt+Tab entry, and minimizing it makes it vanish. WS_EX_APPWINDOW puts
// it on the taskbar like a decorated window; WS_MINIMIZEBOX/WS_SYSMENU let the taskbar
// minimize, restore and close it (there is still no title bar or border).
window_native_setup :: proc() {
	hwnd := win.FindWindowW(nil, win.utf8_to_wstring_alloc("Soldat Reloaded"))
	if hwnd == nil do return
	ex := win.GetWindowLongPtrW(hwnd, win.GWL_EXSTYLE)
	style := win.GetWindowLongPtrW(hwnd, win.GWL_STYLE)
	want_style := style | win.LONG_PTR(win.WS_MINIMIZEBOX | win.WS_SYSMENU)
	if (ex & win.LONG_PTR(win.WS_EX_APPWINDOW)) != 0 {
		if want_style != style {
			win.SetWindowLongPtrW(hwnd, win.GWL_STYLE, want_style)
			win.SetWindowPos(hwnd, nil, 0, 0, 0, 0, win.SWP_NOMOVE | win.SWP_NOSIZE | win.SWP_NOZORDER | win.SWP_NOACTIVATE | win.SWP_FRAMECHANGED)
		}
		return
	}
	// Windows adds the taskbar button when WS_EX_APPWINDOW is set before the window is
	// shown: hide it for the style change and show it again without activating.
	visible := bool(win.IsWindowVisible(hwnd))
	if visible do win.ShowWindow(hwnd, win.SW_HIDE)
	win.SetWindowLongPtrW(hwnd, win.GWL_EXSTYLE, ex | win.LONG_PTR(win.WS_EX_APPWINDOW))
	win.SetWindowLongPtrW(hwnd, win.GWL_STYLE, want_style)
	win.SetWindowPos(hwnd, nil, 0, 0, 0, 0, win.SWP_NOMOVE | win.SWP_NOSIZE | win.SWP_NOZORDER | win.SWP_NOACTIVATE | win.SWP_FRAMECHANGED)
	if visible {
		win.ShowWindow(hwnd, win.SW_SHOWNA)
		win.SetForegroundWindow(hwnd) // SW_SHOWNA doesn't activate: keep the game in front as it starts
	}
}

// False: the caller's SetWindowPosition drag moves the widget (window_drag_move).
window_drag_begin :: proc(x, y: i32) -> bool {
	return false
}

// Move the window during the caller's own drag.
window_drag_move :: proc(pos: [2]i32) {
	rl.SetWindowPosition(pos.x, pos.y)
}

// Where the window is: Windows applies SetWindowPosition at once.
window_position_now :: proc(fallback: [2]i32) -> [2]i32 {
	at := rl.GetWindowPosition()
	return {i32(at.x), i32(at.y)}
}

// The pointer in screen pixels, for the drag's offset.
window_left_button_down :: proc() -> bool {
	return rl.IsMouseButtonDown(.LEFT)
}

window_pointer_pos :: proc(fallback: [2]i32) -> [2]f32 {
	at := rl.GetWindowPosition()
	mouse := rl.GetMousePosition()
	return {at.x + mouse.x, at.y + mouse.y}
}

window_move_os :: proc(pos: [2]i32) {}

window_apply_opacity :: proc(opacity: f32) {
	rl.SetWindowOpacity(opacity)
}

// No panel/bar reservation known here: the whole display is usable. (The Windows taskbar
// is at the bottom and the widget sits at the top right; the hub is centred on the display.)
window_work_area :: proc(monitor: i32) -> (area: [4]i32, ok: bool) {
	at := rl.GetMonitorPosition(monitor)
	return {i32(at.x), i32(at.y), rl.GetMonitorWidth(monitor), rl.GetMonitorHeight(monitor)}, true
}

window_before_fullscreen :: proc() {}

window_desktop_tick :: proc(window: ^Window, purpose: Window_Purpose, dragging: bool, now: f64) {}

window_restore_raise :: proc() {
	hwnd := win.FindWindowW(nil, win.utf8_to_wstring_alloc("Soldat Reloaded"))
	if hwnd != nil {
		win.ShowWindow(hwnd, win.SW_RESTORE) // unminimizes and shows the window
		win.SetForegroundWindow(hwnd)
	}
	rl.SetWindowFocused()
}
