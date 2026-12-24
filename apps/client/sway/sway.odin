#+build linux
package sway

// Sway's i3-compatible IPC socket (`$SWAYSOCK`): just enough of it for the client's own
// window placement and drag. Sway ignores SetWindowPosition, and an EWMH
// `_NET_WM_MOVERESIZE` move is a compositor pointer grab whose release can be swallowed
// (leaving the widget stuck in drag mode); moving the window with
// `move absolute position` over this socket from the client's own drag is deterministic
// and fast.
//
// Each message is `"i3-ipc"`, a native 32-bit payload length, a native 32-bit message
// type, then the payload; the reply has the same header. The types used here are
// RUN_COMMAND (0) and the queries window_x11 asks for. RUN_COMMAND's reply is a JSON array
// of `{"success": bool}` results.

import "core:c"
import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:sys/posix"

MAGIC :: "i3-ipc"
RUN_COMMAND :: u32(0)
GET_WORKSPACES :: u32(1)
GET_OUTPUTS :: u32(3)

Command_Result :: struct {
	success: bool `json:"success"`,
}

// Whether SWAYSOCK names a sway IPC socket.
available :: proc() -> bool {
	sock := os.get_env("SWAYSOCK", context.temp_allocator)
	return sock != "" && os.exists(sock)
}

// The command reply's success: every result in the array must say true. A reply that isn't
// the expected JSON (an older/newer sway shape) is taken as reached.
command_ok :: proc(reply: string, allocator := context.temp_allocator) -> bool {
	results: []Command_Result
	if json.unmarshal(transmute([]u8)reply, &results, allocator = allocator) != nil do return true
	for r in results {
		if !r.success do return false
	}
	return true
}

@(private = "file")
put_u32 :: proc(buf: []u8, v: u32) {
	buf[0] = u8(v)
	buf[1] = u8(v >> 8)
	buf[2] = u8(v >> 16)
	buf[3] = u8(v >> 24)
}

@(private = "file")
get_u32 :: proc(buf: []u8) -> u32 {
	return u32(buf[0]) | u32(buf[1]) << 8 | u32(buf[2]) << 16 | u32(buf[3]) << 24
}

@(private = "file")
read_exact :: proc(fd: posix.FD, buf: []u8) -> bool {
	total := int(len(buf))
	got := 0
	for got < total {
		n := posix.recv(fd, raw_data(buf[got:]), c.size_t(total - got), {})
		if n <= 0 do return false
		got += int(n)
	}
	return true
}

// One IPC request: `kind` with `payload`, its reply (from `allocator`), and whether the
// socket was reached and the whole reply read.
request :: proc(kind: u32, payload: string, allocator := context.temp_allocator) -> (reply: string, ok: bool) {
	sock := os.get_env("SWAYSOCK", allocator)
	if sock == "" do return "", false
	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 do return "", false
	defer posix.close(fd)

	address: posix.sockaddr_un
	address.sun_family = .UNIX
	if len(sock) >= len(address.sun_path) do return "", false
	for i in 0 ..< len(sock) do address.sun_path[i] = c.char(sock[i])
	address.sun_path[len(sock)] = 0
	if posix.connect(fd, cast(^posix.sockaddr)&address, posix.socklen_t(size_of(address))) != .OK do return "", false

	header: [14]u8
	copy(header[:6], MAGIC)
	put_u32(header[6:10], u32(len(payload)))
	put_u32(header[10:14], kind)
	sent := 0
	wire := strings.concatenate({string(header[:]), payload}, context.temp_allocator)
	wire_len := int(len(wire))
	for sent < wire_len {
		n := posix.send(fd, raw_data(wire[sent:]), c.size_t(wire_len - sent), {.NOSIGNAL})
		if n <= 0 do return "", false
		sent += int(n)
	}

	head: [14]u8
	if !read_exact(fd, head[:]) do return "", false
	if string(head[:6]) != MAGIC do return "", false
	size := int(get_u32(head[6:10]))
	if size < 0 || size > 8 * 1024 * 1024 do return "", false
	out := make([]u8, size, allocator)
	if size > 0 && !read_exact(fd, out) do return "", false
	return strings.clone(string(out), allocator), true
}

// Run a sway command (`floating enable, resize set ...`, `move absolute position ...`).
command :: proc(cmd: string, allocator := context.temp_allocator) -> bool {
	reply, reached := request(RUN_COMMAND, cmd, allocator)
	if !reached do return false
	return command_ok(reply, allocator)
}

// A JSON query (`j/...` equivalent: GET_WORKSPACES, GET_OUTPUTS, ...).
query :: proc(kind: u32, allocator := context.temp_allocator) -> (reply: string, ok: bool) {
	return request(kind, "", allocator)
}
