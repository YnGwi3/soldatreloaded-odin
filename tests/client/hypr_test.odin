#+build linux
package client_test

import "core:testing"

import hypr "../../apps/client/hypr"

// Hyprland's `j/clients` JSON is what the window code matches its own process in: the
// address, place and size, float/pin state, and pid.
@(test)
hyprland_clients_parse_from_json :: proc(t: ^testing.T) {
	data := `[
  {"address":"0x5555556a0b20","mapped":true,"hidden":false,"at":[160,90],"size":[960,540],"floating":true,"monitor":0,"class":"Soldat Reloaded","title":"Soldat Reloaded","pid":12345,"xwayland":true,"pinned":false,"fullscreen":0},
  {"address":"0x5555556a0c40","mapped":true,"at":[0,0],"size":[800,600],"floating":false,"class":"kitty","title":"~","pid":999,"xwayland":false,"pinned":true,"fullscreen":2}
]`
	list, ok := hypr.clients_from_json(data)
	testing.expect(t, ok, "the clients list parses")
	testing.expect_value(t, len(list), 2)
	c := list[0]
	testing.expect_value(t, c.address, "0x5555556a0b20")
	testing.expect_value(t, c.pid, i64(12345))
	testing.expect_value(t, c.at, [2]i32{160, 90})
	testing.expect_value(t, c.size, [2]i32{960, 540})
	testing.expect(t, c.floating && !c.pinned, "floating and pinned are read")
	found, hit := hypr.find_client(list, 999)
	testing.expect(t, hit, "the second client is found by pid")
	testing.expect_value(t, found.title, "~")
	testing.expect(t, found.pinned, "a pinned client is read")
	_, missing := hypr.find_client(list, 4321)
	testing.expect(t, !missing, "a pid that is not listed is not found")
}

@(test)
hyprland_clients_reject_garbage :: proc(t: ^testing.T) {
	_, ok := hypr.clients_from_json("not json")
	testing.expect(t, !ok, "garbage is not a clients list")
}

// Monitors carry their layout rect and reserved (bar) area: [left, top, right, bottom].
@(test)
hyprland_monitors_parse_from_json :: proc(t: ^testing.T) {
	data := `[
  {"id":0,"name":"HDMI-A-2","width":2560,"height":1440,"x":1080,"y":0,"reserved":[0,40,0,0],"scale":1.0,"focused":true},
  {"id":1,"name":"HDMI-A-1","width":1080,"height":1920,"x":0,"y":0,"reserved":[0,0,0,0],"scale":1.0,"focused":false}
]`
	list, ok := hypr.monitors_from_json(data)
	testing.expect(t, ok, "the monitors list parses")
	testing.expect_value(t, len(list), 2)
	m := list[0]
	testing.expect_value(t, m.name, "HDMI-A-2")
	testing.expect_value(t, m.x, i32(1080))
	testing.expect_value(t, m.y, i32(0))
	testing.expect_value(t, m.width, i32(2560))
	testing.expect_value(t, m.height, i32(1440))
	testing.expect_value(t, m.reserved, [4]i32{0, 40, 0, 0})
}

// The dispatchers the window code uses: address selectors, exact move/resize, and pin,
// focus and raise.
@(test)
hyprland_dispatcher_commands_address_the_window :: proc(t: ^testing.T) {
	addr := "0xdeadbeef"
	testing.expect_value(t, hypr.move_args(addr, 40, -10), "movewindowpixel exact 40 -10,address:0xdeadbeef")
	testing.expect_value(t, hypr.resize_args(addr, 440, 64), "resizewindowpixel exact 440 64,address:0xdeadbeef")
	testing.expect_value(t, hypr.set_floating_args(addr), "setfloating address:0xdeadbeef")
	testing.expect_value(t, hypr.pin_args(addr), "pin address:0xdeadbeef")
	testing.expect_value(t, hypr.focus_args(addr), "focuswindow address:0xdeadbeef")
	testing.expect_value(t, hypr.raise_args(addr), "alterzorder top,address:0xdeadbeef")
}
