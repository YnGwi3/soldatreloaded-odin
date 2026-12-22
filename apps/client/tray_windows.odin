#+build windows
package main

// Minimize to the Windows notification area. Ctrl+F7 is registered as a global hotkey
// so it brings the hidden window back; a click or double-click on the tray icon does too.
// Queue updates are shown as tray balloon notifications while the game is hidden.

import "base:runtime"
import win "core:sys/windows"

TRAY_CLASS_NAME :: "SoldatReloadedTray"
TRAY_HOTKEY_ID :: 1
TRAY_ICON_ID :: 1
TRAY_CALLBACK_MESSAGE :: win.WM_APP + 1
TRAY_MOD_CONTROL :: u32(0x0002)
TRAY_MOD_NOREPEAT :: u32(0x4000)
TRAY_NIIF_INFO :: u32(0x00000001)

@(private = "file")
tray_message_window: win.HWND
@(private = "file")
tray_game_window: win.HWND
@(private = "file")
tray_icon_data: win.NOTIFYICONDATAW
@(private = "file")
tray_hidden: bool
@(private = "file")
tray_class: win.LPCWSTR
@(private = "file")
tray_class_buf: []u16

@(private = "file")
tray_wide :: proc(buf: []win.WCHAR, text: string) {
	for i in 0 ..< len(buf) do buf[i] = 0
	if len(buf) < 1 do return
	// Allocated and freed with the same allocator. (A temp allocation freed with the
	// heap was crashing the game as it started on Windows.)
	u := win.utf8_to_utf16_alloc(text, runtime.heap_allocator())
	defer delete(u, runtime.heap_allocator())
	n := min(len(u), len(buf) - 1)
	copy(buf[:n], u[:n])
}

@(private = "file")
tray_show :: proc() {
	if tray_hidden && tray_game_window != nil {
		win.ShowWindow(tray_game_window, win.SW_SHOW)
		win.SetForegroundWindow(tray_game_window)
		if tray_message_window != nil do win.UnregisterHotKey(tray_message_window, TRAY_HOTKEY_ID)
	}
	tray_hidden = false
}

@(private = "file")
tray_hide :: proc() {
	if tray_game_window == nil {
		tray_game_window = win.FindWindowW(nil, win.utf8_to_wstring_alloc("Soldat Reloaded"))
	}
	if tray_game_window != nil && !tray_hidden {
		win.ShowWindow(tray_game_window, win.SW_HIDE)
		tray_hidden = true
		if tray_message_window != nil do win.RegisterHotKey(tray_message_window, TRAY_HOTKEY_ID, TRAY_MOD_CONTROL | TRAY_MOD_NOREPEAT, win.VK_F7)
	}
}

@(private = "file")
tray_toggle :: proc() {
	if tray_hidden { tray_show() } else { tray_hide() }
}

@(private = "file")
tray_wnd_proc :: proc "system" (hwnd: win.HWND, msg: win.UINT, wParam: win.WPARAM, lParam: win.LPARAM) -> win.LRESULT {
	context = runtime.default_context()
	switch msg {
	case win.WM_HOTKEY:
		if wParam == TRAY_HOTKEY_ID do tray_toggle()
		return 0
	case TRAY_CALLBACK_MESSAGE:
		event := win.UINT(lParam) & 0xffff
		if event == win.WM_LBUTTONUP || event == win.WM_LBUTTONDBLCLK do tray_show()
		return 0
	}
	return win.DefWindowProcW(hwnd, msg, wParam, lParam)
}

tray_init :: proc() {
	hinstance := win.GetModuleHandleW(nil)
	tray_class_buf = win.utf8_to_utf16_alloc(TRAY_CLASS_NAME, runtime.heap_allocator())
	tray_class = win.wstring(raw_data(tray_class_buf))
	wc: win.WNDCLASSW = {
		lpfnWndProc = tray_wnd_proc,
		hInstance   = win.HANDLE(hinstance),
		lpszClassName = tray_class,
	}
	win.RegisterClassW(&wc)
	tray_message_window = win.CreateWindowExW(0, tray_class, tray_class, 0, 0, 0, 0, 0, win.HWND_MESSAGE, nil, win.HANDLE(hinstance), nil)
	tray_game_window = win.FindWindowW(nil, win.utf8_to_wstring_alloc("Soldat Reloaded"))

	tray_icon_data = {}
	tray_icon_data.cbSize = size_of(win.NOTIFYICONDATAW)
	tray_icon_data.hWnd = tray_message_window
	tray_icon_data.uID = TRAY_ICON_ID
	tray_icon_data.uFlags = win.NIF_ICON | win.NIF_MESSAGE | win.NIF_TIP
	tray_icon_data.uCallbackMessage = TRAY_CALLBACK_MESSAGE
	tray_icon_data.hIcon = win.LoadIconW(nil, transmute(win.LPCWSTR)win.IDI_APPLICATION)
	tray_wide(tray_icon_data.szTip[:], "Soldat Reloaded")
	win.Shell_NotifyIconW(win.NIM_ADD, &tray_icon_data)
}

tray_shutdown :: proc() {
	if tray_message_window != nil {
		win.UnregisterHotKey(tray_message_window, TRAY_HOTKEY_ID)
		win.Shell_NotifyIconW(win.NIM_DELETE, &tray_icon_data)
		win.DestroyWindow(tray_message_window)
		tray_message_window = nil
	}
	if tray_class != nil {
		win.UnregisterClassW(tray_class, win.HANDLE(win.GetModuleHandleW(nil)))
		tray_class = nil
	}
	if len(tray_class_buf) > 0 {
		delete(tray_class_buf, runtime.heap_allocator())
		tray_class_buf = nil
	}
}

tray_minimize :: proc() {
	tray_hide()
}

tray_is_minimized :: proc() -> bool {
	return tray_hidden
}

tray_tick :: proc() {
	if tray_message_window == nil do return
	msg: win.MSG
	for win.PeekMessageW(&msg, tray_message_window, 0, 0, win.PM_REMOVE) {
		win.TranslateMessage(&msg)
		win.DispatchMessageW(&msg)
	}
	// The window can also be restored from the taskbar/Alt+Tab; keep our state in step.
	if tray_hidden && tray_game_window != nil && win.IsWindowVisible(tray_game_window) do tray_hidden = false
}

tray_notify :: proc(title, body: string) {
	if tray_message_window == nil do return
	tray_wide(tray_icon_data.szInfoTitle[:], title)
	tray_wide(tray_icon_data.szInfo[:], body)
	tray_icon_data.uFlags = win.NIF_INFO
	tray_icon_data.dwInfoFlags = TRAY_NIIF_INFO
	win.Shell_NotifyIconW(win.NIM_MODIFY, &tray_icon_data)
}
