#+build linux
package main

// X11 window helpers raylib doesn't wrap, and the Hyprland and sway paths over them.
//
// A normal X11 window manager honours SetWindowPosition, so the hub, game and widget are
// moved by main's window code. On Wayland the client is an XWayland X11 window, and the
// compositor may place windows itself:
//
//   - Hyprland's XWayland window manager ignores SetWindowPosition and EWMH's
//     _NET_WM_MOVERESIZE and _NET_WM_STATE_ABOVE, so under Hyprland (its IPC socket is
//     reachable, HYPRLAND_INSTANCE_SIGNATURE is set) the window is floated, moved, resized,
//     pinned (floating, on every workspace and above normal windows: Hyprland's nearest
//     thing to always-on-top), focused and raised through Hyprland's own dispatchers. The
//     widget's drag follows the pointer with movewindowpixel instead of SetWindowPosition.
//   - sway ignores SetWindowPosition for managed views and _NET_WM_WINDOW_OPACITY, and its
//     `move position` is relative to the workspace (the output's x plus the bar); its IPC
//     socket ($SWAYSOCK) is used for desktop-absolute placement (`move absolute position`),
//     resizing, sticky workspaces, opacity, fullscreen and the widget's client-driven drag.
//     Workspace rects give the usable area below sway's bar for centring the hub and the
//     widget's first corner. Other EWMH window managers use SetWindowPosition and EWMH's
//     _NET_WM_MOVERESIZE drag.
//   - Linux fullscreen is EWMH _NET_WM_STATE_FULLSCREEN (sway's fullscreen command under
//     sway) rather than raylib's ToggleBorderlessWindowed, whose exit briefly turns GLFW
//     decorations on and let sway restore the window with titlebar/border space taken out.
//
// A build against a raylib that can use native Wayland has no X11 display to open: the
// EWMH/sway helpers then do nothing, the window falls back to the compositor's placement,
// and under Hyprland the IPC path still places, pins and drags it (with raylib's mouse for
// the pointer).

import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"

import rl "vendor:raylib"
import "vendor:x11/xlib"

import "hypr"
import "queue"
import "sway"

@(private = "file")
X11_TITLE :: "Soldat Reloaded"

// Whether this process is under Hyprland with its IPC socket, checked once: the window
// code asks every frame, and the environment doesn't change while the client runs.
@(private = "file")
hypr_checked, hypr_active: bool

@(private = "file")
hypr_is_active :: proc() -> bool {
	if !hypr_checked {
		hypr_checked = true
		hypr_active = hypr.available()
	}
	return hypr_active
}

// sway criteria for this process's own window: the pid (set by GLFW on XWayland), so a
// second client running at the same time is never moved or recoloured by these commands.
@(private = "file")
sway_criteria :: proc() -> string {
	return fmt.tprintf("[pid=%d]", os.get_pid())
}

// The client's Hyprland address, once known, and what the slow path last put the window at.
// Kept here (one client window per process) so an idle frame with a synced window makes
// no IPC request at all.
@(private = "file")
hypr_address: string
@(private = "file")
Hypr_Sync :: struct {
	valid:      bool,
	fullscreen: bool,
	purpose:    Window_Purpose,
	pos:        [2]i32,
	size:       [2]i32,
	pinned:     bool,
}
@(private = "file")
hypr_sync: Hypr_Sync
@(private = "file")
hypr_poll_at: f64

// sway ignores _NET_WM_WINDOW_OPACITY (wlroots doesn't read it); its own `opacity` command
// sets it. It also ignores SetWindowPosition for its views, and `move position` is relative
// to the workspace (the output's x plus the bar), so sway placement uses
// `move absolute position` (all outputs' coordinates), resize and floating/sticky state
// through sway's IPC (swaymsg as fallback). A command before the window is mapped matches
// nothing: the sync retries until it takes, then an idle frame makes no request.
@(private = "file")
sway_opacity: f32 = -1
@(private = "file")
sway_opacity_try_at: f64
@(private = "file")
Sway_Sync :: struct {
	valid:      bool,
	purpose:    Window_Purpose,
	fullscreen: bool,
	pos:        [2]i32,
	size:       [2]i32,
}
@(private = "file")
sway_sync: Sway_Sync
@(private = "file")
sway_sync_try_at: f64

@(private = "file")
sway_active :: proc() -> bool {
	return !hypr_is_active() && os.get_env("SWAYSOCK", context.temp_allocator) != ""
}

@(private = "file")
sway_run :: proc(command: string) -> bool {
	if sway.available() {
		if sway.command(command) do return true
	}
	// Fall back to the CLI if the socket answered nothing (or the command failed there).
	state, _, _, _ := os.process_exec({command = {"swaymsg", command}}, context.temp_allocator)
	return state.exit_code == 0
}

// What the Linux window asks the X server for fullscreen: EWMH `_NET_WM_STATE_FULLSCREEN`
// (standard on X11 window managers, sway and Hyprland's XWayland), instead of raylib's
// ToggleBorderlessWindowed. That toggle sets GLFW_DECORATED true to leave fullscreen and
// then we set it false again; when sway caught the decorated moment, it restored the
// floating window with its title bar and borders taken out of the client size
// (768x432 became 764x405). Sway gets its own synchronous `fullscreen enable/disable`
// through swaymsg; the state here is so only a real leave sends the remove request.
@(private = "file")
linux_fullscreen: bool

@(private = "file")
x11_set_fullscreen :: proc(fullscreen: bool) {
	d := xlib.OpenDisplay(nil)
	if d == nil do return
	defer xlib.CloseDisplay(d)
	root := xlib.DefaultRootWindow(d)
	if root == 0 do return
	win := x11_find(d, root)
	if win == 0 do return
	m: xlib.XEvent
	m.xclient.type = .ClientMessage
	m.xclient.window = win
	m.xclient.message_type = xlib.InternAtom(d, "_NET_WM_STATE", false)
	m.xclient.format = 32
	m.xclient.data.l[0] = 1 if fullscreen else 0 // _NET_WM_STATE_ADD / _NET_WM_STATE_REMOVE
	m.xclient.data.l[1] = int(xlib.InternAtom(d, "_NET_WM_STATE_FULLSCREEN", false))
	m.xclient.data.l[2] = 0
	m.xclient.data.l[3] = 1 // source indication: the application
	xlib.SendEvent(d, root, false, {.SubstructureRedirect, .SubstructureNotify}, &m)
	xlib.Flush(d)
}

// Fullscreen on `monitor` (Linux): move the window onto that display first, then ask for
// fullscreen. sway is asked synchronously; other compositors get the EWMH message.
window_enter_fullscreen :: proc(monitor: i32) {
	at := rl.GetMonitorPosition(monitor)
	mw, mh := rl.GetMonitorWidth(monitor), rl.GetMonitorHeight(monitor)
	if sway_active() {
		command := fmt.tprintf(
			"%s floating enable, sticky disable, resize set %d %d, move absolute position %d %d, fullscreen enable",
			sway_criteria(), mw, mh, i32(at.x), i32(at.y),
		)
		if sway_run(command) {
			linux_fullscreen = true
			sway_sync = {valid = true, purpose = .Game, fullscreen = true, pos = {i32(at.x), i32(at.y)}, size = {mw, mh}}
			return
		}
	}
	rl.SetWindowPosition(i32(at.x), i32(at.y))
	rl.SetWindowSize(mw, mh)
	window_move_os({i32(at.x), i32(at.y)})
	x11_set_fullscreen(true)
	linux_fullscreen = true
	sway_sync.valid = false
	hypr_sync.valid = false
}

// Leave fullscreen (Linux), restoring the window as an ordinary borderless window.
window_leave_fullscreen :: proc() {
	if !linux_fullscreen do return
	linux_fullscreen = false
	if sway_active() {
		_ = sway_run(fmt.tprintf("%s fullscreen disable", sway_criteria()))
		sway_sync.valid = false
		return
	}
	x11_set_fullscreen(false)
	sway_sync.valid = false
	hypr_sync.valid = false
}

@(private = "file")
sway_sync_opacity :: proc(opacity: f32, now: f64) {
	if sway_opacity == opacity do return
	if os.get_env("SWAYSOCK", context.temp_allocator) == "" {
		sway_opacity = opacity // not sway: GLFW's X property is all there is to set
		return
	}
	if now < sway_opacity_try_at do return
	sway_opacity_try_at = now + 0.25
	criteria := fmt.tprintf("%s opacity %.2f", sway_criteria(), clamp(opacity, 0, 1))
	if sway_run(criteria) do sway_opacity = opacity
}

// Keep a sway window floated where `purpose` asks it, resized to the bar/hub/windowed size,
// and sticky while it is the queue widget (so the bar follows the player across
// workspaces). The drag is sway's own EWMH move; it is left alone until the button comes up.
@(private = "file")
sway_sync_window :: proc(window: ^Window, purpose: Window_Purpose, dragging: bool, now: f64) {
	if os.get_env("SWAYSOCK", context.temp_allocator) == "" do return
	if dragging && purpose == .Widget do return
	fullscreen := purpose == .Game && window.mode == .Fullscreen
	want_pos := window.pos
	if purpose == .Widget do want_pos = window.widget_pos
	want_size := window.size
	if sway_sync.valid && sway_sync.purpose == purpose && sway_sync.fullscreen == fullscreen && sway_sync.pos == want_pos && sway_sync.size == want_size do return
	if now < sway_sync_try_at do return
	sway_sync_try_at = now + 0.15
	// A fullscreen view is left to the compositor's fullscreen; only let go of the sticky
	// widget state (the X11 fullscreen request goes out first in window_before_fullscreen).
	if fullscreen {
		command := fmt.tprintf("%s sticky disable", sway_criteria())
		if sway_run(command) do sway_sync = {valid = true, purpose = purpose, fullscreen = true, pos = want_pos, size = want_size}
		return
	}
	sticky := "sticky enable" if purpose == .Widget else "sticky disable"
	command := fmt.tprintf(
		"%s floating enable, %s, resize set %d %d, move absolute position %d %d",
		sway_criteria(), sticky, want_size.x, want_size.y, want_pos.x, want_pos.y,
	)
	if purpose == .Widget do command = strings.concatenate({command, ", focus"})
	if sway_run(command) {
		sway_sync = {valid = true, purpose = purpose, fullscreen = fullscreen, pos = want_pos, size = want_size}
	}
}

// Set the window's opacity: GLFW's X11 backend sets _NET_WM_WINDOW_OPACITY (honoured by
// X11 window managers and Hyprland's XWayland), and sway gets its `opacity` command in
// window_desktop_tick.
window_apply_opacity :: proc(opacity: f32) {
	rl.SetWindowOpacity(opacity)
}

window_native_setup :: proc() {}

@(private = "file")
Sway_Rect_JSON :: struct {
	x, y, width, height: i32,
}
@(private = "file")
Sway_Workspace_JSON :: struct {
	output:  string,
	visible: bool,
	rect:    Sway_Rect_JSON,
}

// sway's visible workspace on `monitor`, which is the monitor's area below/above its bar
// (the reserved strut): the hub centres and the widget starts inside it, so a top bar
// doesn't cover the bar's title line.
@(private = "file")
sway_work_area :: proc(monitor: i32) -> (area: [4]i32, ok: bool) {
	if !sway_active() do return
	reply, reached := sway.query(sway.GET_WORKSPACES)
	if !reached || len(reply) == 0 do return
	list: []Sway_Workspace_JSON
	if json.unmarshal(transmute([]u8)reply, &list, allocator = context.temp_allocator) != nil do return
	name := string(rl.GetMonitorName(monitor))
	at := rl.GetMonitorPosition(monitor)
	mw, mh := rl.GetMonitorWidth(monitor), rl.GetMonitorHeight(monitor)
	for w in list {
		if !w.visible || w.rect.width <= 0 || w.rect.height <= 0 do continue
		hit := name != "" && w.output == name
		if !hit {
			cx := w.rect.x + w.rect.width / 2
			cy := w.rect.y + w.rect.height / 2
			hit = cx >= i32(at.x) && cx < i32(at.x) + mw && cy >= i32(at.y) && cy < i32(at.y) + mh
		}
		if hit do return {w.rect.x, w.rect.y, w.rect.width, w.rect.height}, true
	}
	return
}

// Hyprland's `j/monitors` reserved area: [left, top, right, bottom].
@(private = "file")
hypr_work_area :: proc(monitor: i32) -> (area: [4]i32, ok: bool) {
	list, listed := hypr.monitors()
	if !listed do return
	name := string(rl.GetMonitorName(monitor))
	at := rl.GetMonitorPosition(monitor)
	mw, mh := rl.GetMonitorWidth(monitor), rl.GetMonitorHeight(monitor)
	for m in list {
		hit := (name != "" && m.name == name) || (m.x == i32(at.x) && m.y == i32(at.y) && m.width == mw && m.height == mh)
		if !hit do continue
		res := m.reserved
		w := m.width - res[0] - res[2]
		h := m.height - res[1] - res[3]
		if w > 0 && h > 0 do return {m.x + res[0], m.y + res[1], w, h}, true
	}
	return
}

// The usable rectangle of `monitor` (x, y, width, height): the display without its panels
// and bars, when the compositor can say (sway's workspace rect, Hyprland's reserved area).
// False when unknown: the caller uses the whole display.
window_work_area :: proc(monitor: i32) -> (area: [4]i32, ok: bool) {
	if hypr_is_active() do return hypr_work_area(monitor)
	return sway_work_area(monitor)
}

@(private = "file")
hypr_set_address :: proc(address: string) {
	if address == "" || address == hypr_address do return
	if hypr_address != "" do delete(hypr_address)
	hypr_address = strings.clone(address)
}

// This process's client as Hyprland lists it.
@(private = "file")
hypr_self :: proc() -> (client: hypr.Client, ok: bool) {
	return hypr.client_for_pid(i64(os.get_pid()), context.temp_allocator)
}

// This process's client address, queried once and kept.
@(private = "file")
hypr_self_address :: proc() -> (address: string, ok: bool) {
	if hypr_address != "" do return hypr_address, true
	client, found := hypr_self()
	if !found do return "", false
	hypr_set_address(client.address)
	return hypr_address, true
}

// The client's window on `d`, under `w`, by its title.
@(private = "file")
x11_find :: proc(d: ^xlib.Display, w: xlib.Window) -> xlib.Window {
	name: cstring
	// XFetchName and XQueryTree return nonzero on success (the Xlib Status type is only
	// their C signature's, not 0-for-success as the other property calls are).
	if i32(xlib.FetchName(d, w, &name)) != 0 && name != nil {
		hit := strings.contains(string(name), X11_TITLE)
		xlib.Free(cast(rawptr)name)
		if hit do return w
	}
	root, parent: xlib.Window
	children: [^]xlib.Window
	count: u32
	if i32(xlib.QueryTree(d, w, &root, &parent, &children, &count)) == 0 do return 0
	defer if children != nil do xlib.Free(cast(rawptr)children)
	for i in 0 ..< int(count) {
		if found := x11_find(d, children[i]); found != 0 do return found
	}
	return 0
}

// Whether the window manager lists EWMH _NET_WM_MOVERESIZE: sway, KDE, GNOME, Xfce and
// most others do; a bare X server or a window manager without EWMH does not.
@(private = "file")
x11_moveresize_supported :: proc(d: ^xlib.Display, root: xlib.Window) -> bool {
	want := xlib.InternAtom(d, "_NET_WM_MOVERESIZE", false)
	if want == 0 do return false
	supported := xlib.InternAtom(d, "_NET_SUPPORTED", false)
	if supported == 0 do return false
	actual_type: xlib.Atom
	actual_format: i32
	nitems, after: uint
	data: rawptr
	if xlib.GetWindowProperty(d, root, supported, 0, 4096, false, xlib.XA_ATOM, &actual_type, &actual_format, &nitems, &after, &data) != 0 do return false
	if data == nil do return false
	defer xlib.Free(data)
	if actual_format != 32 do return false
	atoms := cast([^]xlib.Atom)data
	for i in 0 ..< int(nitems) do if atoms[i] == want do return true
	return false
}

// Keep the Hyprland-floated window where `purpose` asks it, and pinned while it is the
// queue widget. The slow path runs on a purpose change, a size/position change, or until
// the window first appears in Hyprland's client list; an idle synced frame makes no
// request. While the widget is up a poll every half second adopts a move the user made in
// Hyprland itself, so the bar is remembered there next time.
window_desktop_tick :: proc(window: ^Window, purpose: Window_Purpose, dragging: bool, now: f64) {
	if !hypr_is_active() {
		sway_sync_opacity(window.opacity, now)
		sway_sync_window(window, purpose, dragging, now)
		return
	}
	fullscreen := purpose == .Game && window.mode == .Fullscreen
	want_pin := purpose == .Widget
	want_pos := window.pos
	if purpose == .Widget do want_pos = window.widget_pos
	want_size := window.size
	move, resize := true, true
	if fullscreen do move, resize = false, false

	// A drag moves the window itself through window_drag_move: keep the sync in step so the
	// slow path doesn't move it back mid-drag.
	if purpose == .Widget && dragging && hypr_sync.valid && hypr_sync.purpose == .Widget {
		hypr_sync.pos = window.widget_pos
		return
	}
	if hypr_sync.valid && hypr_sync.purpose == purpose && hypr_sync.fullscreen == fullscreen && hypr_sync.pos == want_pos && hypr_sync.size == want_size && hypr_sync.pinned == want_pin {
		if purpose != .Widget || dragging || now < hypr_poll_at do return
		hypr_poll_at = now + 0.5
		client, found := hypr_self()
		if !found do return
		hypr_set_address(client.address)
		if !client.floating do _ = hypr.set_floating(client.address)
		if !client.pinned do _ = hypr.toggle_pin(client.address)
		if client.at != window.widget_pos {
			clamped := queue.widget_position_clamp(client.at, window.size, window.widget_area)
			window.widget_pos = clamped
			hypr_sync.pos = clamped
			if clamped != client.at do _ = hypr.move_window(client.address, clamped.x, clamped.y)
		}
		return
	}

	client, found := hypr_self()
	if !found do return // mapped but not listed yet: try again next frame
	hypr_set_address(client.address)
	if !client.floating {
		if !hypr.set_floating(client.address) {
			log.debugf("queue widget: Hyprland would not float the window yet")
			return
		}
	}
	if client.pinned != want_pin {
		if !hypr.toggle_pin(client.address) {
			log.debugf("queue widget: Hyprland would not %s the window", "pin" if want_pin else "unpin")
			return
		}
	}
	if !dragging {
		if resize && client.size != want_size {
			if !hypr.resize_window(client.address, want_size.x, want_size.y) {
				log.debugf("queue widget: Hyprland would not resize the window to %dx%d", want_size.x, want_size.y)
				return
			}
		}
		if move && client.at != want_pos {
			if !hypr.move_window(client.address, want_pos.x, want_pos.y) {
				log.debugf("queue widget: Hyprland would not move the window to %d,%d", want_pos.x, want_pos.y)
				return
			}
		}
	}
	hypr_sync = {valid = true, fullscreen = fullscreen, purpose = purpose, pos = want_pos, size = want_size, pinned = want_pin}
	hypr_poll_at = now + 0.5
}

// Whether the window manager owns the drag from `x, y` (pointer root coordinates), with
// the left button held: true when the EWMH move message was sent, false when the caller's
// own drag should run instead. Hyprland ignores _NET_WM_MOVERESIZE, so its drag follows the
// pointer with window_drag_move.
window_drag_begin :: proc(x, y: i32) -> bool {
	// Hyprland and sway both have an IPC move the client drives from the pointer; an EWMH
	// move is left for other window managers.
	if hypr_is_active() || sway_active() do return false
	d := xlib.OpenDisplay(nil)
	if d == nil {
		log.debugf("queue widget: no X display to drag with")
		return false
	}
	defer xlib.CloseDisplay(d)
	root := xlib.DefaultRootWindow(d)
	if root == 0 do return false
	win := x11_find(d, root)
	if win == 0 {
		log.debugf("queue widget: window not found for the drag")
		return false
	}
	if !x11_moveresize_supported(d, root) {
		log.debugf("queue widget: _NET_WM_MOVERESIZE unsupported, dragging with SetWindowPosition")
		return false
	}
	m: xlib.XEvent
	m.xclient.type = .ClientMessage
	m.xclient.window = win
	m.xclient.message_type = xlib.InternAtom(d, "_NET_WM_MOVERESIZE", false)
	m.xclient.format = 32
	m.xclient.data.l[0] = int(x)
	m.xclient.data.l[1] = int(y)
	m.xclient.data.l[2] = 8 // _NET_WM_MOVERESIZE_MOVE
	m.xclient.data.l[3] = 1 // button 1
	m.xclient.data.l[4] = 1 // source indication: the application
	xlib.SendEvent(d, root, false, {.SubstructureRedirect, .SubstructureNotify}, &m)
	xlib.Flush(d)
	log.debugf("queue widget: the window manager is moving the window")
	return true
}

// Move the window during a caller-owned drag: Hyprland's movewindowpixel under Hyprland,
// sway's move absolute position over its IPC under sway, SetWindowPosition elsewhere.
window_drag_move :: proc(pos: [2]i32) {
	if hypr_is_active() {
		if address, ok := hypr_self_address(); ok do _ = hypr.move_window(address, pos.x, pos.y)
		return
	}
	if sway_active() {
		_ = sway.command(fmt.tprintf("move absolute position %d %d", pos.x, pos.y))
		return
	}
	rl.SetWindowPosition(pos.x, pos.y)
}

// Where the window is now: under Hyprland the widget's kept position is the truth (moves
// are sent there); elsewhere the X server's own answer (a compositor that moved the window
// in an EWMH drag doesn't tell raylib promptly), falling back to raylib's.
window_position_now :: proc(fallback: [2]i32) -> [2]i32 {
	if hypr_is_active() do return fallback
	if pos, ok := x11_window_origin(); ok do return pos
	at := rl.GetWindowPosition()
	return {i32(at.x), i32(at.y)}
}

// The client window's top-left in root coordinates, as the X server has it.
@(private = "file")
x11_window_origin :: proc() -> (pos: [2]i32, ok: bool) {
	d := xlib.OpenDisplay(nil)
	if d == nil do return
	defer xlib.CloseDisplay(d)
	root := xlib.DefaultRootWindow(d)
	if root == 0 do return
	win := x11_find(d, root)
	if win == 0 do return
	x, y: i32
	child: xlib.Window
	if bool(xlib.TranslateCoordinates(d, win, root, 0, 0, &x, &y, &child)) do return {x, y}, true
	return
}

// Whether the left mouse button is down, from the X server's pointer mask when there is
// an X display. During an EWMH compositor-owned drag the release event can go to the
// compositor instead of the client, leaving raylib's button state stuck down; the mask
// clears either way, so the drag ends and the widget buttons work again.
window_left_button_down :: proc() -> bool {
	d := xlib.OpenDisplay(nil)
	if d != nil {
		defer xlib.CloseDisplay(d)
		root := xlib.DefaultRootWindow(d)
		if root != 0 {
			root_return, child: xlib.Window
			root_x, root_y, win_x, win_y: i32
			mask: xlib.KeyMask
			if bool(xlib.QueryPointer(d, root, &root_return, &child, &root_x, &root_y, &win_x, &win_y, &mask)) {
				return (u32(mask) & (1 << 8)) != 0 // Button1Mask
			}
		}
	}
	return rl.IsMouseButtonDown(.LEFT)
}

// The pointer in screen pixels, queried from the X server whenever there is an X display
// (moving the window through sway/Hyprland doesn't move it under raylib's mouse). Without
// one (a native Wayland backend) it is `fallback` plus raylib's window-relative mouse
// under Hyprland, and raylib's window position plus the mouse elsewhere.
window_pointer_pos :: proc(fallback: [2]i32) -> [2]f32 {
	d := xlib.OpenDisplay(nil)
	if d != nil {
		defer xlib.CloseDisplay(d)
		root := xlib.DefaultRootWindow(d)
		if root != 0 {
			root_return, child: xlib.Window
			root_x, root_y, win_x, win_y: i32
			mask: xlib.KeyMask
			if bool(xlib.QueryPointer(d, root, &root_return, &child, &root_x, &root_y, &win_x, &win_y, &mask)) {
				return {f32(root_x), f32(root_y)}
			}
		}
	}
	mouse := rl.GetMousePosition()
	if hypr_is_active() do return {f32(fallback.x) + mouse.x, f32(fallback.y) + mouse.y}
	at := rl.GetWindowPosition()
	return {at.x + mouse.x, at.y + mouse.y}
}

// Ask sway to put the window at `pos`, when under sway; Hyprland gets movewindowpixel.
// One short-lived request per placement (a mode change or the widget's first corner),
// never per frame; window_desktop_tick retries with the rest of the sway state if the
// window wasn't mapped yet. `move absolute position` is in all outputs' coordinates:
// plain `move position` is relative to the workspace (the output's x and the bar), which
// put a window on a right-hand monitor over a full output's width too far right.
window_move_os :: proc(pos: [2]i32) {
	if hypr_is_active() {
		if address, ok := hypr_self_address(); ok do _ = hypr.move_window(address, pos.x, pos.y)
		return
	}
	if !sway_active() do return
	_ = sway_run(fmt.tprintf("%s move absolute position %d %d", sway_criteria(), pos.x, pos.y))
}

// Before asking the X server for a borderless fullscreen: under Hyprland a tiled or pinned
// window would fullscreen its tile or stay pinned, so float it and let it go first.
window_before_fullscreen :: proc() {
	if hypr_is_active() {
		client, found := hypr_self()
		if !found do return
		hypr_set_address(client.address)
		if !client.floating do _ = hypr.set_floating(client.address)
		if client.pinned do _ = hypr.toggle_pin(client.address)
		hypr_sync.valid = false
		return
	}
	if os.get_env("SWAYSOCK", context.temp_allocator) != "" {
		// A sticky or tiled view would not fullscreen as an ordinary floating window.
		_ = sway_run(fmt.tprintf("%s floating enable, sticky disable", sway_criteria()))
		sway_sync.valid = false
	}
}

// Bring the window back after a minimize and to the front: under Hyprland unpin it, focus
// and raise it through its dispatchers; otherwise the EWMH activation request, map it again
// and raise it, and ask sway to focus it (sway only marks an activation request urgent by
// default, and focusing an iconified window brings it back).
window_restore_raise :: proc() {
	if hypr_is_active() {
		if rl.IsWindowMinimized() do rl.RestoreWindow()
		client, found := hypr_self()
		if found {
			hypr_set_address(client.address)
			if client.pinned do _ = hypr.toggle_pin(client.address)
			_ = hypr.focus_window(client.address)
			_ = hypr.raise_window(client.address)
			hypr_sync.valid = false // the next tick re-checks size, place and pins
		}
		rl.SetWindowFocused()
		return
	}
	rl.SetWindowFocused()
	d := xlib.OpenDisplay(nil)
	if d != nil {
		root := xlib.DefaultRootWindow(d)
		win := x11_find(d, root) if root != 0 else 0
		if win != 0 {
			xlib.MapRaised(d, win)
			xlib.SetInputFocus(d, win, .RevertToPointerRoot, xlib.CurrentTime)
			xlib.Flush(d)
		}
		xlib.CloseDisplay(d)
	}
	if sway_active() {
		_ = sway_run(fmt.tprintf("%s focus", sway_criteria()))
	}
}
