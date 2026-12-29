#+build windows
package main

// Windows window helpers: making the borderless window a real taskbar/Alt+Tab window,
// bringing it back for ACCEPT or a widget's OPEN, and the widget's drag. Windows honours
// SetWindowPosition, so the client drags the widget itself and opacity is raylib's
// (glfwSetWindowOpacity's layered window); raylib's RestoreWindow does nothing on a window
// that isn't resizable, so the window is restored and raised through the Win32 calls the
// old tray code used. The pointer, window and monitor bounds are Win32's own, in the
// physical screen pixels this per-monitor DPI-aware process works in.

import win "core:sys/windows"

import rl "vendor:raylib"

@(private = "file")
window_hwnd :: proc() -> win.HWND {
	return cast(win.HWND)rl.GetWindowHandle()
}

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

// Move the window during the widget's drag.
window_drag_move :: proc(pos: [2]i32) {
	rl.SetWindowPosition(pos.x, pos.y)
}

// Where the window is: the desktop's own rectangle. raylib's cached window position can
// lag behind a move made earlier in the frame, which the drag then fed back into itself.
window_position_now :: proc(fallback: [2]i32) -> [2]i32 {
	if hwnd := window_hwnd(); hwnd != nil {
		rect: win.RECT
		if bool(win.GetWindowRect(hwnd, &rect)) do return {rect.left, rect.top}
	}
	at := rl.GetWindowPosition()
	return {i32(at.x), i32(at.y)}
}

// The window's own answer, for the `-widgettest` drag trace in main.odin.
window_origin_probe :: proc() -> (pos: [2]i32, ok: bool) {
	return window_position_now({0, 0}), true
}

// The pointer in screen pixels and whether the left button is down. GetCursorPos is
// absolute and does not depend on where the window was last placed; raylib's window
// position plus relative mouse moved with the window and made a drag accelerate toward
// the screen's corners. GetAsyncKeyState catches the release even if it is delivered
// elsewhere.
window_pointer :: proc(fallback: [2]i32) -> (pos: [2]f32, down: bool) {
	at: win.POINT
	if bool(win.GetCursorPos(&at)) {
		pos = {f32(at.x), f32(at.y)}
	} else {
		mouse := rl.GetMousePosition()
		pos = {f32(fallback.x) + mouse.x, f32(fallback.y) + mouse.y}
	}
	// GetAsyncKeyState is the physical button, so a GLFW state left down by a release
	// delivered while the window was unfocused can't keep the drag alive after the mouse
	// is let go.
	state := u16(win.GetAsyncKeyState(win.VK_LBUTTON))
	down = (state & 0x8000) != 0
	return
}

window_move_os :: proc(pos: [2]i32) {}

window_apply_opacity :: proc(opacity: f32) {
	rl.SetWindowOpacity(opacity)
}

// The monitor's work area: the display less its taskbar and any docked bars, in screen
// pixels. raylib's monitor rectangle uses Win32's virtual-screen coordinates, so it is
// matched to the HMONITOR Windows knows it by.
window_work_area :: proc(monitor: i32) -> (area: [4]i32, ok: bool) {
	at := rl.GetMonitorPosition(monitor)
	w, h := rl.GetMonitorWidth(monitor), rl.GetMonitorHeight(monitor)
	if w <= 0 || h <= 0 do return
	rect := win.RECT{left = i32(at.x), top = i32(at.y), right = i32(at.x) + w, bottom = i32(at.y) + h}
	hmon := win.MonitorFromRect(&rect, .MONITOR_DEFAULTTONEAREST)
	if hmon == nil do return
	info: win.MONITORINFO
	info.cbSize = u32(size_of(win.MONITORINFO))
	if !bool(win.GetMonitorInfoW(hmon, &info)) do return
	work := info.rcWork
	if work.right <= work.left || work.bottom <= work.top do return
	return {work.left, work.top, work.right - work.left, work.bottom - work.top}, true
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
