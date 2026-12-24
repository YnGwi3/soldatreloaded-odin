package client_test

// The client's line (apps/client/net) and its demos (apps/client/demo) against a real
// server on the loopback: the join, the round's map and its snapshots, a team chosen,
// chat, the map window's question, a map the client lacks fetched from the server, a
// demo recorded and played back, and the browser asking a server what it plays. Real
// sockets, so the tests run one at a time on their own port.
//
//   odin test tests/client -define:ODIN_TEST_THREADS=1

import sa "core:container/small_array"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:testing"
import "core:time"

import "../../apps/client/demo"
import "../../apps/client/input"
import "../../apps/client/online"
import "../../apps/server"
import "../../core/game"
import network "../../core/network"
import res "../../core/resources"
import "../../core/utils"

PORT :: 40024
ROUNDS :: 600 // of 5 ms: three seconds at most for anything to come

// A server, and a client's line to it with the world it plays.
Session :: struct {
	sv:       ^server.Server,
	config:   res.Server_Config,
	n:        online.Line,
	game:     ^game.Game, // the client's, made on the first Map
	recorder: ^demo.Recorder, // the session recorded, while it is
}

session_open :: proc(s: ^Session, data_dir := game.DATA_DIR, protocol := network.Protocol.NMS) -> bool {
	s.sv = new(server.Server)
	s.config = res.DEFAULT_SERVER_CONFIG
	s.config.server.port = PORT
	s.config.server.hostname = "Test server"
	s.config.server.capture_limit = 7
	weapons := res.Weapon_Table{}
	if protocol == .Mach do weapons = res.GATHER_WEAPONS
	if !server.server_init(s.sv, {config = &s.config, data_dir = data_dir, first_map = "ctf_Ash", weapons = weapons, protocol = protocol}) do return false
	if !online.line_init(&s.n) do return false
	hello := network.Msg_Hello{primary = .AK74, secondary = .Knife}
	utils.short_string_set(&hello.name, "Tester")
	online.line_connect(&s.n, fmt.tprintf("127.0.0.1:%d", PORT), hello, protocol)
	return true
}

@(test)
mach_join_and_play :: proc(t: ^testing.T) {
	s := new(Session)
	defer free(s)
	testing.expect(t, session_open(s, protocol = .Mach))
	defer session_close(s)

	testing.expect(t, until(s, joined), "joined a Mach server, with its world and snapshots")
	testing.expect_value(t, s.n.protocol, network.Protocol.Mach)
	testing.expect_value(t, utils.short_string_text(&s.n.map_name), "ctf_Ash")
	testing.expect_value(t, utils.short_string_text(&s.n.hostname), "Test server")
	testing.expect(t, !s.n.rope && !s.n.downroll, "Mach map's current extras came through the extension")
	testing.expect(t, .Shuriken in s.n.guns_off && .Lightsaber in s.n.guns_off, "Mach leaves the current-only guns off")

	// Chat, a command and a placement all come back over the Mach dialect.
	testing.expect(t, online.line_say(&s.n, "/team 1", false, false))
	placed := until(s, proc(s: ^Session) -> bool {
		me := &s.game.world.soldiers[s.n.slot]
		return me.active && me.team == .Alpha && !me.vitals.dead
	})
	testing.expect(t, placed, "placed on alpha")

	testing.expect(t, online.line_say(&s.n, "mach hello", false, false))
	heard := until(s, proc(s: ^Session) -> bool {
		for &chat in sa.slice(&s.n.inbox) {
			if chat.slot == s.n.slot && utils.short_string_text(&chat.text) == "mach hello" do return true
		}
		return false
	})
	testing.expect(t, heard, "the line came back")
	for &chat in sa.slice(&s.n.inbox) {
		if chat.slot == s.n.slot && utils.short_string_text(&chat.text) == "mach hello" {
			testing.expect_value(t, utils.short_string_text(&chat.name), "Tester")
		}
	}

	online.line_map_query(&s.n, 0)
	answered := until(s, proc(s: ^Session) -> bool {return online.line_take_map_reply(&s.n)})
	testing.expect(t, answered, "the map window's question answered")
}

session_close :: proc(s: ^Session) {
	online.line_shutdown(&s.n)
	if s.game != nil {
		game.game_destroy(s.game)
		free(s.game)
	}
	server.server_destroy(s.sv)
	free(s.sv)
}

// A frame: the server's, the line polled, the client's world made on a Map, and its tick
// on the server's word, standing still.
pump :: proc(s: ^Session) {
	server.server_pump(s.sv, 0.005)
	online.line_poll(&s.n, s.game)
	if online.line_take_map(&s.n) {
		if s.game == nil {
			s.game = new(game.Game)
			assert(game.game_init(s.game, game.DEFAULT_GAME_SETTINGS, authority = false))
		}
		assert(game.game_start_round(s.game, utils.short_string_text(&s.n.map_name), seed = 1, data_dir = s.n.map_dir))
		online.line_clock_apply(&s.n, s.game) // as the match's world_make
	}
	if s.recorder != nil do demo.recorder_frame(s.recorder)
	if s.game != nil && online.line_live(&s.n) {
		online.line_begin_tick(&s.n, s.game, 0)
		view := s.game.world.tick
		commands: [game.MAX_PLAYERS]game.Command
		for &soldier, i in s.game.world.soldiers {
			soldier.remote = game.Soldier_Id(i) != s.n.slot
			if soldier.remote do commands[i] = game.soldier_last_command(&soldier, online.line_quiet(&s.n, game.Soldier_Id(i)))
		}
		game.game_tick(s.game, &commands)
		online.line_tick(&s.n, s.game)
		if s.recorder != nil {
			me := &s.game.world.soldiers[s.n.slot]
			demo.recorder_tick(s.recorder, view, commands[s.n.slot], {}, me if me.active else nil)
		}
	}
	online.line_flush(&s.n)
	time.sleep(5 * time.Millisecond)
}

// Pumped until `done`, or the rounds run out.
until :: proc(s: ^Session, done: proc(s: ^Session) -> bool) -> bool {
	for _ in 0 ..< ROUNDS {
		pump(s)
		if done(s) do return true
	}
	return false
}

joined :: proc(s: ^Session) -> bool {
	return online.line_live(&s.n) && s.game != nil && s.n.stream.stats.arrived > 10
}

@(test)
join_and_play :: proc(t: ^testing.T) {
	s := new(Session)
	defer free(s)
	testing.expect(t, session_open(s))
	defer session_close(s)

	testing.expect(t, until(s, joined), "joined, with the round's world and its snapshots")
	testing.expect_value(t, utils.short_string_text(&s.n.map_name), "ctf_Ash")
	testing.expect_value(t, utils.short_string_text(&s.n.hostname), "Test server")
	testing.expect_value(t, s.n.limit, 7)
	testing.expect_value(t, s.n.map_dir, game.DATA_DIR) // the map here is the server's
	id := online.hwid()
	text := utils.short_string_text(&id)
	testing.expect(t, len(text) == 0 || len(text) == 11, "the hardware ID is eleven digits, or none")
	for c in text do testing.expect(t, (c >= '0' && c <= '9') || (c >= 'A' && c <= 'F'), "in hex, in capitals")

	// a team chosen in the chat: the server places me on it
	testing.expect(t, online.line_say(&s.n, "/team 1", false, false))
	placed := until(s, proc(s: ^Session) -> bool {
		me := &s.game.world.soldiers[s.n.slot]
		return me.active && me.team == .Alpha && !me.vitals.dead
	})
	testing.expect(t, placed, "placed on alpha")

	// a line said comes back from the server, mine
	testing.expect(t, online.line_say(&s.n, "hello there", false, false))
	heard := until(s, proc(s: ^Session) -> bool {
		for &chat in sa.slice(&s.n.inbox) {
			if chat.slot == s.n.slot && utils.short_string_text(&chat.text) == "hello there" do return true
		}
		return false
	})
	testing.expect(t, heard, "the line came back")

	// the map window's question answered
	online.line_map_query(&s.n, 0)
	answered := until(s, proc(s: ^Session) -> bool {return online.line_take_map_reply(&s.n)})
	testing.expect(t, answered, "the map window's question answered")
	testing.expect(t, s.n.map_reply.count >= 1 && s.n.map_reply.map_name.length > 0, "with a map")
}

// The round's clock, on joining and at a restart, is the server's from the world's first
// tick, before any snapshot: not the game's own fifteen minutes.
@(test)
clock_from_the_map :: proc(t: ^testing.T) {
	s := new(Session)
	defer free(s)
	testing.expect(t, session_open(s))
	defer session_close(s)
	MINUTE :: 60 * game.TICK_RATE
	s.sv.game.round.time_left = 7 * MINUTE // a round well under way, of a ten-minute limit
	s.sv.game.settings.time_limit = 10 * MINUTE
	made := until(s, proc(s: ^Session) -> bool {return s.game != nil})
	testing.expect(t, made && s.n.stream.applied == 0, "the world made, no snapshot applied yet")
	testing.expectf(t, made && s.game.round.time_left <= 7 * MINUTE && s.game.round.time_left > 7 * MINUTE - game.TICK_RATE,
		"the joiner's clock is the round's as the Map told it: %d", s.game.round.time_left if made else 0)
	testing.expect(t, until(s, joined))

	server.server_change_map(s.sv, "ctf_Ash") // a restart: the next round, on a full clock
	restarted := false
	for _ in 0 ..< ROUNDS {
		pump(s)
		if ended, is_ended := &s.sv.game.round.phase.(game.Ended); is_ended do ended.countdown = min(ended.countdown, 2) // the scores stand a tick, not five seconds
		if s.n.round == 2 && s.n.stream.applied == 0 && s.game.world.tick <= 1 {
			restarted = true
			break
		}
	}
	testing.expect(t, restarted, "the round restarted, its world made before any snapshot")
	testing.expectf(t, restarted && s.game.round.time_left > 10 * MINUTE - game.TICK_RATE,
		"the restarted round's clock is the server's limit: %d", s.game.round.time_left)
}

// The server's ctf_Ash isn't the client's (one byte of its header differs), and it has
// a scenery image of its own: the client fetches both, keeps them among its downloads,
// and plays on it. A file in the map's folder it doesn't draw with isn't offered.
@(test)
map_fetched :: proc(t: ^testing.T) {
	SERVER_DATA :: "test_fetch_data"
	defer os.remove_all(SERVER_DATA)
	defer os.remove_all(online.DOWNLOADS_DIR)
	ash, read := os.read_entire_file("data/maps/ctf_Ash.pms", context.allocator)
	testing.expect(t, read == nil)
	defer delete(ash)
	ash[84] ~= 0xFF // the map's random id: the same map, another file
	os.make_directory_all(SERVER_DATA + "/maps/ctf_Ash/scenery-gfx")
	testing.expect(t, utils.write_file(SERVER_DATA + "/maps/ctf_Ash.pms", ash))
	polymap, loaded := res.map_load(game.DATA_DIR, "ctf_Ash", context.temp_allocator)
	testing.expect(t, loaded && len(polymap.scenery) > 0, "ctf_Ash draws with scenery")
	image := fmt.tprintf("%s.png", filepath.stem(polymap.scenery[0]))
	ART :: "the map's own image, as far as the line can tell"
	testing.expect(t, utils.write_file(fmt.tprintf("%s/maps/ctf_Ash/scenery-gfx/%s", SERVER_DATA, image), transmute([]u8)string(ART)))
	testing.expect(t, utils.write_file(SERVER_DATA + "/maps/ctf_Ash/scenery-gfx/unused.png", transmute([]u8)string("not drawn")))

	s := new(Session)
	defer free(s)
	testing.expect(t, session_open(s, data_dir = SERVER_DATA))
	defer session_close(s)

	testing.expect(t, until(s, joined), "joined, once the map came")
	testing.expect_value(t, s.n.map_dir, online.DOWNLOADS_DIR)
	kept, kept_read := os.read_entire_file(online.DOWNLOADS_DIR + "/maps/ctf_Ash.pms", context.allocator)
	defer delete(kept)
	testing.expect(t, kept_read == nil && string(kept) == string(ash), "the server's map, kept as it came")
	art, art_read := os.read_entire_file(fmt.tprintf("%s/maps/ctf_Ash/scenery-gfx/%s", online.DOWNLOADS_DIR, image), context.allocator)
	defer delete(art)
	testing.expect(t, art_read == nil && string(art) == ART, "and its own image, in the map's folder of downloads")
	testing.expect(t, !os.exists(online.DOWNLOADS_DIR + "/maps/ctf_Ash/scenery-gfx/unused.png"), "but nothing it doesn't draw with")
	dirs := online.map_art_dirs("ctf_Ash")
	classic := res.mod_make(res.MODS_DIR, nil)
	defer res.mod_destroy(&classic)
	found, has := res.map_image(classic, dirs[:], "scenery-gfx", polymap.scenery[0])
	testing.expect(t, has && filepath.base(found.path) == image, "which the map's scenery is drawn with, before Classic's")
}

// A game recorded as it is played, then played back on the same line: the same map, as
// many ticks, the snapshots heard again, my soldier in it.
@(test)
demo_round_trip :: proc(t: ^testing.T) {
	PATH :: "test_demos/round.srdm"
	defer os.remove_all("test_demos")
	s := new(Session)
	defer free(s)
	testing.expect(t, session_open(s))
	defer session_close(s)
	testing.expect(t, until(s, joined))
	online.line_say(&s.n, "/team 2", false, false)

	recorder := new(demo.Recorder)
	defer free(recorder)
	header := demo.Header{date = 1234, slot = u8(s.n.slot), map_name = s.n.map_name}
	utils.short_string_set(&header.name, "Tester")
	testing.expect(t, demo.recorder_open(recorder, PATH, header), "the demo is written")
	heard_before := s.n.stream.stats.arrived
	demo.recorder_join(recorder, &s.n)
	s.recorder = recorder
	s.n.tap = proc(user: rawptr, data: []u8, kind: network.Msg_Kind) {
		if kind != .Map && kind != .Map_Part do demo.recorder_packet((^demo.Recorder)(user), data)
	}
	s.n.tap_user = recorder
	for _ in 0 ..< 240 do pump(s)
	s.n.tap = nil
	s.recorder = nil
	live := s.n.stream.stats.arrived - heard_before
	recorded := recorder.ticks
	demo.recorder_close(recorder)
	testing.expect(t, recorded > 100, "ticks were recorded")

	player := new(demo.Player)
	defer free(player)
	why, opened := demo.player_open(player, PATH)
	testing.expectf(t, opened, "the demo opens: %s", why)
	defer demo.player_close(player)
	testing.expect_value(t, player.header.ticks, recorded)
	testing.expect_value(t, utils.short_string_text(&player.header.name), "Tester")
	testing.expect_value(t, utils.short_string_text(&player.header.map_name), "ctf_Ash")
	testing.expect_value(t, game.Soldier_Id(player.header.slot), s.n.slot)

	// played back as the match plays it
	n := &s.n
	online.line_play(n, game.Soldier_Id(player.header.slot))
	g := new(game.Game)
	defer free(g)
	testing.expect(t, game.game_init(g, game.DEFAULT_GAME_SETTINGS, authority = false))
	defer game.game_destroy(g)
	made := false
	ticks: u32
	present := false
	loop: for {
		switch record in demo.player_next(player) {
		case []u8:
			online.line_feed(n, g if made else nil, record)
		case demo.Frame:
			if online.line_take_map(n) {
				made = game.game_start_round(g, utils.short_string_text(&n.map_name), seed = 1, data_dir = n.map_dir)
			}
		case ^demo.Tick:
			n.stream.view_at = record.view
			online.line_begin_tick(n, g, 0)
			commands: [game.MAX_PLAYERS]game.Command
			commands[n.slot] = record.command
			game.game_tick(g, &commands)
			ticks += 1
			present ||= record.present && g.world.soldiers[n.slot].active
		case nil:
			break loop
		}
	}
	testing.expect(t, made, "the demo's world was made from its Map")
	testing.expect_value(t, ticks, recorded)
	testing.expect(t, n.stream.stats.arrived >= live, "its snapshots were heard again")
	testing.expect(t, present, "my soldier is in it")
}

// The captures in a recorded demo, found as it opens, for its timeline: alpha's then
// bravo's, each when its snapshot came; the scores the recording began with not taken
// for captures.
@(test)
demo_caps_found :: proc(t: ^testing.T) {
	PATH :: "test_demos/caps.srdm"
	defer os.remove_all("test_demos")
	s := new(Session)
	defer free(s)
	testing.expect(t, session_open(s))
	defer session_close(s)
	testing.expect(t, until(s, joined))
	s.sv.game.round.captures[.Alpha] = 2 // a round under way: not captures of the demo's
	for _ in 0 ..< 30 do pump(s) // heard before the recording begins, in the snapshots it joins with

	recorder := new(demo.Recorder)
	defer free(recorder)
	header := demo.Header{date = 1234, slot = u8(s.n.slot), map_name = s.n.map_name}
	testing.expect(t, demo.recorder_open(recorder, PATH, header), "the demo is written")
	demo.recorder_join(recorder, &s.n)
	s.recorder = recorder
	s.n.tap = proc(user: rawptr, data: []u8, kind: network.Msg_Kind) {
		if kind != .Map && kind != .Map_Part do demo.recorder_packet((^demo.Recorder)(user), data)
	}
	s.n.tap_user = recorder
	for _ in 0 ..< 60 do pump(s)
	alpha_at := recorder.ticks
	s.sv.game.round.captures[.Alpha] += 1
	for _ in 0 ..< 60 do pump(s)
	bravo_at := recorder.ticks
	s.sv.game.round.captures[.Bravo] += 1
	for _ in 0 ..< 60 do pump(s)
	s.n.tap = nil
	s.recorder = nil
	demo.recorder_close(recorder)

	player := new(demo.Player)
	defer free(player)
	why, opened := demo.player_open(player, PATH)
	testing.expectf(t, opened, "the demo opens: %s", why)
	defer demo.player_close(player)
	caps := demo.player_caps(player)
	defer delete(caps)
	testing.expectf(t, len(caps) == 2, "two captures, not the two it began with: %v", caps)
	if len(caps) != 2 do return
	testing.expect_value(t, caps[0].team, res.Team.Alpha)
	testing.expect_value(t, caps[1].team, res.Team.Bravo)
	testing.expectf(t, caps[0].tick >= alpha_at && caps[0].tick < bravo_at, "alpha's when it came: %d, scored at %d", caps[0].tick, alpha_at)
	testing.expectf(t, caps[1].tick >= bravo_at && caps[1].tick < bravo_at + 30, "bravo's when it came: %d, scored at %d", caps[1].tick, bravo_at)
}

// A clip's recording, kept in memory: saved part way, it is a demo as any, its world made
// from its Map and its ticks as many as were kept; and it records on after the save.
@(test)
demo_clip_saved :: proc(t: ^testing.T) {
	PATH :: "test_demos/clip.srdm"
	defer os.remove_all("test_demos")
	s := new(Session)
	defer free(s)
	testing.expect(t, session_open(s))
	defer session_close(s)
	testing.expect(t, until(s, joined))
	for _ in 0 ..< 30 do pump(s) // a round under way, a clip begun in it

	recorder := new(demo.Recorder)
	defer free(recorder)
	defer demo.recorder_close(recorder)
	header := demo.Header{date = 1234, slot = u8(s.n.slot), map_name = s.n.map_name}
	demo.recorder_open_memory(recorder, header)
	testing.expect(t, demo.recording(recorder), "recording in memory")
	demo.recorder_join(recorder, &s.n)
	s.recorder = recorder
	s.n.tap = proc(user: rawptr, data: []u8, kind: network.Msg_Kind) {
		if kind != .Map && kind != .Map_Part do demo.recorder_packet((^demo.Recorder)(user), data)
	}
	s.n.tap_user = recorder
	for _ in 0 ..< 90 do pump(s)
	kept := recorder.ticks
	testing.expect(t, demo.recorder_save(recorder, PATH), "the clip is written")
	for _ in 0 ..< 10 do pump(s)
	testing.expect(t, recorder.ticks > kept, "and records on")
	s.n.tap = nil
	s.recorder = nil

	player := new(demo.Player)
	defer free(player)
	why, opened := demo.player_open(player, PATH)
	testing.expectf(t, opened, "the clip opens: %s", why)
	defer demo.player_close(player)
	testing.expect_value(t, player.header.ticks, kept)
	g := new(game.Game)
	defer free(g)
	testing.expect(t, game.game_init(g, game.DEFAULT_GAME_SETTINGS, authority = false))
	defer game.game_destroy(g)
	n := &s.n
	online.line_play(n, game.Soldier_Id(player.header.slot))
	made := false
	ticks: u32
	loop: for {
		switch record in demo.player_next(player) {
		case []u8:
			online.line_feed(n, g if made else nil, record)
		case demo.Frame:
			if online.line_take_map(n) do made = game.game_start_round(g, utils.short_string_text(&n.map_name), seed = 1, data_dir = n.map_dir)
		case ^demo.Tick:
			ticks += 1
		case nil:
			break loop
		}
	}
	testing.expect(t, made, "its world made from its Map")
	testing.expect_value(t, ticks, kept)
}

// The browser's queries: a server on the list asked what it plays, and answering.
@(test)
browser_asks :: proc(t: ^testing.T) {
	s := new(Session)
	defer free(s)
	testing.expect(t, session_open(s))
	defer session_close(s)

	b := new(online.Browser)
	defer free(b)
	b.count = 1
	b.servers[0] = {address = {ip = utils.short_string(15, "127.0.0.1"), port = PORT}, nonce = 42, sent = -1e9}
	testing.expect(t, network.query_socket_open(&b.socket))
	b.state = .Querying
	for _ in 0 ..< ROUNDS {
		pump(s)
		online.browser_pump(b)
		if b.state == .Done do break
	}
	defer online.browser_close(b)
	testing.expect_value(t, b.state, online.Browser_State.Done)
	testing.expect_value(t, b.answered, 1)
	info := &b.servers[0].info
	testing.expect_value(t, utils.short_string_text(&info.hostname), "Test server")
	testing.expect_value(t, utils.short_string_text(&info.map_name), "ctf_Ash")
	testing.expect_value(t, info.protocol, u16(network.VERSION))
}

// A server given as one, host:port/password: split at the first slash, which an
// address never has, and joined back the same; no slash, no password.
@(test)
test_target_split :: proc(t: ^testing.T) {
	address, password, has := online.target_split(" 1.2.3.4:23073/se/cret ")
	testing.expect(t, address == "1.2.3.4:23073" && password == "se/cret" && has)
	address, password, has = online.target_split("1.2.3.4:23073")
	testing.expect(t, address == "1.2.3.4:23073" && password == "" && !has)
	testing.expect_value(t, online.target_join("1.2.3.4:23073", "abc"), "1.2.3.4:23073/abc")
	testing.expect_value(t, online.target_join("1.2.3.4:23073", ""), "1.2.3.4:23073")
}

// A grenade wound up and the change pressed: the grenade is let go of, as the original's
// ControlSprite lets go of a key held before a second goes down, and is thrown; the
// change is the tick's. Two gone down together, the reload gives way.
@(test)
test_grenade_out_on_change :: proc(t: ^testing.T) {
	g := new(game.Game)
	defer free(g)
	testing.expect(t, game.game_init(g, game.DEFAULT_GAME_SETTINGS, true))
	testing.expect(t, game.game_start_round(g, "ctf_Ash", seed = 7))
	defer game.game_destroy(g)
	game.apply_ruling(&g.world, &g.resources, game.Respawn{
		target = 0, life = 1, team = .Alpha, primary = .AK74, secondary = .Knife,
		pos = game.spawn_point(g.world.polymap, .Alpha, &g.world.rng),
	})
	keys: input.Input
	me := &g.world.soldiers[0]
	step :: proc(g: ^game.Game, keys: ^input.Input) -> game.Command {
		commands: [game.MAX_PLAYERS]game.Command
		commands[0] = input.input_take_command(keys, g.world.tick + 1, g.world.soldiers[0].body.pos + {100, 0})
		game.game_tick(g, &commands)
		return commands[0]
	}
	for _ in 0 ..< 120 do step(g, &keys) // past the cease-fire
	testing.expect_value(t, me.arsenal.grenades, 1)

	keys.held = {.Throw}
	for i := 0; me.pose.body.id != .Throw || me.pose.body.frame <= 20; i += 1 {
		step(g, &keys)
		if i > 200 {
			testing.fail_now(t, "the grenade wound up")
		}
	}
	testing.expect_value(t, me.arsenal.grenades, 1)
	keys.held = {.Throw, .Change}
	keys.pressed = {.Change}
	command := step(g, &keys)
	testing.expect(t, .Throw not_in command.buttons && .Change in command.buttons, "the grenade let go of, the change pressed")
	testing.expect_value(t, me.arsenal.grenades, 0)
	testing.expect_value(t, me.pose.body.id, res.Animation_Id.Change)

	keys = {held = {.Reload, .Change}}
	command = step(g, &keys)
	testing.expect(t, .Change in command.buttons && .Reload not_in command.buttons, "the reload gives way")
}

// Wire 49: the line takes the lobby's gather redirect once, with the address it names.
@(test)
gather_redirect_message :: proc(t: ^testing.T) {
	testing.expect(t, network.net_init())
	defer network.net_shutdown()
	n := new(online.Line)
	defer free(n)
	testing.expect(t, online.line_init(n))
	defer online.line_shutdown(n)

	m: network.Msg_Gather_Redirect
	utils.short_string_set(&m.address, "127.0.0.1:24074")
	utils.short_string_set(&m.note, "The gather is starting.")
	buf: [network.MTU]u8
	bytes := network.build(buf[:], .Gather_Redirect, network.msg_gather_redirect, &m)
	testing.expect(t, bytes != nil)
	online.line_feed(n, nil, bytes)
	got, ok := online.line_take_redirect(n)
	testing.expect(t, ok)
	testing.expect_value(t, utils.short_string_text(&got.address), "127.0.0.1:24074")
	testing.expect_value(t, utils.short_string_text(&got.note), "The gather is starting.")
	_, again := online.line_take_redirect(n)
	testing.expect(t, !again, "a redirect is taken once")
}
