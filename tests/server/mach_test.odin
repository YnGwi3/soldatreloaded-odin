package server_test

import "core:testing"
import "core:time"

import enet "vendor:ENet"

import "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"
import "../../apps/server"

// A server started with -protocol:mach: this tree's client (an extended Hello) and a
// v0.14.0-style client (the old Hello alone) both join; the current one is told the
// old Map plus the extension that carries its current fields. The query reports v0.14.0.

MACH_TEST_PORT :: 40025

Mc_Client :: struct {
	link:        net.Link,
	name:        string,
	extended:    bool,
	welcomed:    bool,
	denied:      bool,
	denial:      net.Msg_Denied,
	mapped:      bool,
	map_msg:     net.Msg_Map,
	map_info:    bool,
	info:        net.Msg_Map,
	weapons:     bool,
	weapons_msg: net.Msg_Weapons,
	closed:      bool,
}

mc_open :: proc(c: ^Mc_Client, name: string, extended: bool) -> bool {
	c^ = {name = name, extended = extended}
	return net.net_connect_protocol(&c.link, "127.0.0.1", MACH_TEST_PORT, .Mach)
}

mc_hello :: proc(c: ^Mc_Client) {
	hello := net.Msg_Hello{version = net.MACH_VERSION, primary = .AK74, secondary = .Knife, hwid = utils.short_string(11, "0123456789A")}
	utils.short_string_set(&hello.name, c.name)
	net.protocol_send_message(.Mach, c.extended, c.link.peer, .Hello, net.msg_hello, &hello)
}

mc_parse_nms :: proc(c: ^Mc_Client, bytes: []u8) {
	b := net.buffer_reader(bytes)
	kind: net.Msg_Kind
	net.msg_kind(&b, &kind)
	if !net.buffer_ok(&b) do return
	#partial switch kind {
	case .Welcome:
		m: net.Msg_Welcome
		net.msg_welcome(&b, &m)
		c.welcomed = true
	case .Denied:
		m: net.Msg_Denied
		net.msg_denied(&b, &m)
		c.denial = m
		c.denied = true
	case .Map:
		m: net.Msg_Map
		net.msg_map(&b, &m)
		c.map_msg = m
		c.mapped = true
	case .Mach_Map_Info:
		m: net.Msg_Map
		net.msg_map(&b, &m)
		c.info = m
		c.map_info = true
	case .Weapons:
		m: net.Msg_Weapons
		net.msg_weapons(&b, &m)
		c.weapons_msg = m
		c.weapons = true
	}
}

mc_pump :: proc(c: ^Mc_Client) {
	e: net.Event
	for c.link.host != nil && net.net_poll(&c.link, &e, 0) != .None {
		switch e.kind {
		case .None:
		case .Connect:
			mc_hello(c)
		case .Disconnect:
			c.closed = true
		case .Message:
			if e.msg == .Mach_Extension {
				if inner := net.mach_unwrap_extension(e.data[:e.size]); inner != nil {
					mc_parse_nms(c, inner)
				}
				continue
			}
			if e.msg == .Snapshot do continue
			translated: [net.MTU]u8
			if bytes := net.mach_to_nms_message(e.msg, e.data[:e.size], translated[:]); bytes != nil {
				mc_parse_nms(c, bytes)
			}
		}
	}
}

@(test)
mach_server_handshake_and_extensions :: proc(t: ^testing.T) {
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	sv := new(server.Server)
	defer free(sv)
	config := res.DEFAULT_SERVER_CONFIG
	config.server.port = MACH_TEST_PORT
	config.server.hostname = "Mach Test"
	testing.expect(t, server.server_init(sv, {
		config = &config,
		data_dir = game.DATA_DIR,
		first_map = "ctf_Ash",
		weapons = res.GATHER_WEAPONS,
		protocol = .Mach,
	}))
	defer server.server_destroy(sv)

	modern, old := new(Mc_Client), new(Mc_Client)
	defer {free(modern); free(old)}
	testing.expect(t, mc_open(modern, "Modern", true))
	testing.expect(t, mc_open(old, "Old", false))
	defer {
		net.net_close(&modern.link)
		net.net_close(&old.link)
	}

	for _ in 0 ..< 300 {
		server.server_pump(sv, 0.01)
		mc_pump(modern)
		mc_pump(old)
		if modern.welcomed && modern.mapped && modern.map_info && modern.weapons &&
		   (old.welcomed || old.denied) {
			break
		}
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, modern.welcomed, "this tree's Mach client joined")
	testing.expect(t, modern.mapped, "the old Map came")
	testing.expect(t, modern.map_info, "the current Map's extra fields came as an extension")
	testing.expect(t, modern.weapons, "the weapon table came")
	testing.expect(t, old.welcomed, "a v0.14.0-style Hello joined the Mach server")

	// Mach leaves the current-only gameplay off.
	testing.expect(t, !modern.info.rope && !modern.info.downroll, "no rope or glide roll on Mach")
	testing.expect(t, .Shuriken in modern.info.guns_off && .Lightsaber in modern.info.guns_off, "no shuriken or lightsaber on Mach")
	testing.expect_value(t, utils.short_string_text(&modern.map_msg.map_name), "ctf_Ash")
	testing.expect_value(t, utils.short_string_text(&modern.info.hostname), "Mach Test")
	testing.expect(t, modern.weapons_msg.weapons[.Frag_Grenade].ammo != 0, "the old weapon numbering mapped")

	// A query says v0.14.0's version.
	socket := enet.socket_create(.DATAGRAM)
	testing.expect(t, socket != enet.SOCKET_NULL)
	defer enet.socket_destroy(socket)
	any := enet.Address{host = enet.HOST_ANY}
	enet.socket_bind(socket, &any)
	enet.socket_set_option(socket, .NONBLOCK, 1)
	to := enet.Address{port = MACH_TEST_PORT}
	enet.address_set_host(&to, "127.0.0.1")
	request: [net.QUERY_REQUEST_SIZE]u8
	testing.expect(t, net.datagram_send(socket, &to, net.query_write_request(request[:], 77)), "the query went")
	answered := false
	reply: [256]u8
	for _ in 0 ..< 300 {
		server.server_pump(sv, 0.01)
		from: enet.Address
		if answer := net.datagram_receive(socket, &from, reply[:]); answer != nil {
			info, ok := net.query_read_reply(answer, 77)
			testing.expect(t, ok, "the reply reads")
			testing.expect_value(t, info.protocol, u16(net.MACH_VERSION))
			answered = true
			break
		}
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, answered, "the Mach query was answered")
}
