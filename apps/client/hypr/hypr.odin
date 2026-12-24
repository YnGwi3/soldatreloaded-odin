#+build linux
package hypr

// Hyprland's IPC socket: just enough of it for the queue widget and the client's window
// placement. Hyprland's XWayland window manager ignores SetWindowPosition (and EWMH's
// _NET_WM_MOVERESIZE and _NET_WM_STATE_ABOVE), so under Hyprland the window is floated,
// moved, resized, pinned and focused through `hyprctl`'s own dispatchers instead.
//
// The socket is `$XDG_RUNTIME_DIR/hypr/$HYPRLAND_INSTANCE_SIGNATURE/.socket.sock` (older
// Hyprland: `/tmp/hypr/<signature>/.socket.sock`). Each request opens a fresh connection,
// writes the command, shuts down its write half and reads until the compositor closes the
// connection: Hyprland handles connections synchronously, so a connection must never be
// left open. A request is a `j/...` query (`j/clients`), a `dispatch ...`, or a `keyword ...`.
//
// The window is addressed by its `address` from `j/clients`, matched by this process's PID.
// Dispatchers return `ok` on success and an error message otherwise.

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"

SIGNATURE_ENV :: "HYPRLAND_INSTANCE_SIGNATURE"

// One client from `j/clients`, the fields the window code needs.
Client :: struct {
	address:    string `json:"address"`,
	pid:        i64    `json:"pid"`,
	title:      string `json:"title"`,
	class:      string `json:"class"`,
	at:         [2]i32 `json:"at"`,
	size:       [2]i32 `json:"size"`,
	floating:   bool   `json:"floating"`,
	pinned:     bool   `json:"pinned"`,
	fullscreen: i32    `json:"fullscreen"`,
}

// `j/clients` parsed. The slice and its strings come from `allocator` (temporary by
// default: the caller copies what it keeps).
clients_from_json :: proc(data: string, allocator := context.temp_allocator) -> (clients: []Client, ok: bool) {
	if json.unmarshal(transmute([]u8)data, &clients, allocator = allocator) != nil do return nil, false
	return clients, true
}

// One monitor from `j/monitors`, the fields the placement code needs: its layout rect and
// what panels/bars reserve on each side, in the order [left, top, right, bottom].
Monitor :: struct {
	name:     string  `json:"name"`,
	x:        i32     `json:"x"`,
	y:        i32     `json:"y"`,
	width:    i32     `json:"width"`,
	height:   i32     `json:"height"`,
	reserved: [4]i32  `json:"reserved"`,
}

monitors_from_json :: proc(data: string, allocator := context.temp_allocator) -> (monitors: []Monitor, ok: bool) {
	if json.unmarshal(transmute([]u8)data, &monitors, allocator = allocator) != nil do return nil, false
	return monitors, true
}

// The client with `pid`, if Hyprland lists one.
find_client :: proc(clients: []Client, pid: i64) -> (client: Client, ok: bool) {
	for c in clients {
		if c.pid == pid do return c, true
	}
	return
}

// The request socket's path, when this process runs under Hyprland and the socket exists.
socket_path :: proc(allocator := context.temp_allocator) -> (path: string, ok: bool) {
	signature := os.get_env(SIGNATURE_ENV, allocator)
	if signature == "" do return "", false
	if runtime := os.get_env("XDG_RUNTIME_DIR", allocator); runtime != "" {
		p := fmt.tprintf("%s/hypr/%s/.socket.sock", runtime, signature)
		if os.exists(p) do return p, true
	}
	p := fmt.tprintf("/tmp/hypr/%s/.socket.sock", signature)
	if os.exists(p) do return p, true
	return "", false
}

// Whether this process is under Hyprland with a reachable IPC socket. The caller falls
// back to plain X11/sway when false.
available :: proc() -> bool {
	_, ok := socket_path(context.temp_allocator)
	return ok
}

// One request to Hyprland: the reply (from `allocator`), and whether the socket was
// reached and the whole reply read. The connection is closed before returning.
request :: proc(command: string, allocator := context.temp_allocator) -> (reply: string, ok: bool) {
	path, has_path := socket_path(allocator)
	if !has_path do return "", false

	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 do return "", false
	defer posix.close(fd)

	address: posix.sockaddr_un
	address.sun_family = .UNIX
	if len(path) >= len(address.sun_path) do return "", false
	for i in 0 ..< len(path) do address.sun_path[i] = c.char(path[i])
	address.sun_path[len(path)] = 0
	if posix.connect(fd, cast(^posix.sockaddr)&address, posix.socklen_t(size_of(address))) != .OK do return "", false

	payload := transmute([]u8)command
	payload_len := int(len(payload))
	sent := 0
	for sent < payload_len {
		n := posix.send(fd, raw_data(payload[sent:]), c.size_t(payload_len - sent), {.NOSIGNAL})
		if n <= 0 do return "", false
		sent += int(n)
	}
	posix.shutdown(fd, .WR)

	received: [dynamic]u8
	defer delete(received)
	chunk: [4096]u8
	for {
		n := posix.recv(fd, &chunk[0], len(chunk), {})
		if n < 0 do return "", false
		if n == 0 do break
		append(&received, ..chunk[:int(n)])
	}
	return strings.clone(string(received[:]), allocator), true
}

// `dispatch ...` succeeds when Hyprland says `ok`; an error is a message, not an exit code.
dispatch_ok :: proc(arguments: string) -> bool {
	reply, reached := request(fmt.tprintf("dispatch %s", arguments), context.temp_allocator)
	return reached && strings.trim_space(reply) == "ok"
}

// The Hyprland window selector for a client address.
selector :: proc(address: string) -> string {
	return fmt.tprintf("address:%s", address)
}

move_args :: proc(address: string, x, y: i32) -> string {
	return fmt.tprintf("movewindowpixel exact %d %d,%s", x, y, selector(address))
}

resize_args :: proc(address: string, width, height: i32) -> string {
	return fmt.tprintf("resizewindowpixel exact %d %d,%s", width, height, selector(address))
}

set_floating_args :: proc(address: string) -> string {
	return fmt.tprintf("setfloating %s", selector(address))
}

pin_args :: proc(address: string) -> string {
	return fmt.tprintf("pin %s", selector(address))
}

focus_args :: proc(address: string) -> string {
	return fmt.tprintf("focuswindow %s", selector(address))
}

raise_args :: proc(address: string) -> string {
	return fmt.tprintf("alterzorder top,%s", selector(address))
}

move_window :: proc(address: string, x, y: i32) -> bool {
	return dispatch_ok(move_args(address, x, y))
}

resize_window :: proc(address: string, width, height: i32) -> bool {
	return dispatch_ok(resize_args(address, width, height))
}

// Float the window (setfloating is a set, not a toggle).
set_floating :: proc(address: string) -> bool {
	return dispatch_ok(set_floating_args(address))
}

// Pin toggles: the caller checks `pinned` from `j/clients` first. Pinned floating windows
// stay above normal windows and on every workspace; Hyprland has no plain "always on top".
toggle_pin :: proc(address: string) -> bool {
	return dispatch_ok(pin_args(address))
}

focus_window :: proc(address: string) -> bool {
	return dispatch_ok(focus_args(address))
}

raise_window :: proc(address: string) -> bool {
	return dispatch_ok(raise_args(address))
}

// All of Hyprland's clients, and the one for `pid`.
clients :: proc(allocator := context.temp_allocator) -> (list: []Client, ok: bool) {
	reply, reached := request("j/clients", allocator)
	if !reached do return nil, false
	return clients_from_json(reply, allocator)
}

client_for_pid :: proc(pid: i64, allocator := context.temp_allocator) -> (client: Client, ok: bool) {
	list, listed := clients(allocator)
	if !listed do return
	return find_client(list, pid)
}

// All of Hyprland's monitors, with their reserved (panel/bar) areas.
monitors :: proc(allocator := context.temp_allocator) -> (list: []Monitor, ok: bool) {
	reply, reached := request("j/monitors", allocator)
	if !reached do return nil, false
	return monitors_from_json(reply, allocator)
}
