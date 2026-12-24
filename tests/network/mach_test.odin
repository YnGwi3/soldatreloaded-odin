package network_test

import "core:fmt"
import "core:testing"

import "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"

// Mach is v0.14.0's wire, kept beside the current one. These tests hold its field
// tables to v0.14.0's, round-trip its messages and streams, and check the extension
// wrapper and the current->NMS translations the server and client use.

@(test)
mach_field_tables_are_v014 :: proc(t: ^testing.T) {
	testing.expect_value(t, len(net.MACH_SOLDIER_OWNED_FIELDS), 30)
	testing.expect_value(t, len(net.MACH_SOLDIER_SERVED_FIELDS), 37)
	testing.expect_value(t, len(net.MACH_SOLDIER_LOADOUT_FIELDS), 2)
	testing.expect_value(t, len(net.MACH_THING_FIELDS), 21)
	testing.expect_value(t, len(net.MACH_LOOK_FIELDS), 10)
	testing.expect_value(t, len(net.MACH_WEAPONS_FIELDS), 238)
	testing.expect_value(t, len(net.MACH_SHOT_END_FIELDS), 7)
	testing.expect_value(t, len(net.MACH_DAMAGE_FIELDS), 5)
	testing.expect_value(t, len(net.MACH_KILL_FIELDS), 10)
	testing.expect_value(t, len(net.MACH_RESPAWN_FIELDS), 6)
	testing.expect_value(t, len(net.MACH_HIT_CLAIM_FIELDS), 16)
	testing.expect_value(t, len(net.MACH_SHOT_HIT_FIELDS), 12)
	testing.expect_value(t, len(net.MACH_BLAST_CLAIM_FIELDS), 52)

	testing.expect_value(t, net.MACH_SOLDIER_OWNED_FIELDS[0].name, "body.pos")
	testing.expect_value(t, net.MACH_SOLDIER_OWNED_FIELDS[len(net.MACH_SOLDIER_OWNED_FIELDS) - 1].name, "antics.can_mercy")
	testing.expect_value(t, net.MACH_SOLDIER_SERVED_FIELDS[0].name, "active")
	testing.expect_value(t, net.MACH_SOLDIER_SERVED_FIELDS[len(net.MACH_SOLDIER_SERVED_FIELDS) - 1].name, "player.ping")
	testing.expect_value(t, net.MACH_LOOK_FIELDS[0].name, "gostek")
	testing.expect_value(t, net.MACH_LOOK_FIELDS[len(net.MACH_LOOK_FIELDS) - 1].name, "eyewear")

	// The fields added since v0.14.0 are not on the old wire, and the old enum widths
	// are kept.
	for f in net.MACH_SOLDIER_OWNED_FIELDS {
		testing.expect(t, f.name != "controls.glide_roll_dir" && f.name != "controls.glide_roll_used", "no glide roll")
		testing.expect(t, !(f.name == "rope.phase" || f.name == "rope.tip"), "no rope")
	}
	for f in net.MACH_SOLDIER_SERVED_FIELDS {
		testing.expect(t, f.name != "gear" && f.name != "loadout.gear" && f.name != "player.look.hair_custom", "no current-only field")
	}
	testing.expect_value(t, net.MACH_WEAPONS_FIELDS[0].name, "weapons[0].damage")
	testing.expect_value(t, net.MACH_WEAPONS_FIELDS[len(net.MACH_WEAPONS_FIELDS) - 1].name, "weapons[16].leg_modifier")
	weapon_max := u32(0)
	for f in net.MACH_SOLDIER_OWNED_FIELDS {
		if f.name == "arsenal.primary.weapon" do weapon_max = f.max
	}
	testing.expect_value(t, weapon_max, 16)
}

@(test)
mach_hello_and_map :: proc(t: ^testing.T) {
	hello := net.Msg_Hello {
		version   = net.MACH_VERSION,
		primary   = .Frag_Grenade,
		secondary = .Knife,
		gear      = .Jets,
	}
	utils.short_string_set(&hello.name, "A rather long Mach player name")
	utils.short_string_set(&hello.password, "secret")
	utils.short_string_set(&hello.token, "account-token")
	hello.queue_only = true
	hello.hwid = utils.short_string(11, "0123456789A")

	// An old client's Hello has no extension.
	buf: [net.MTU]u8
	old_bytes := net.mach_build_message(buf[:], .Hello, &hello, false)
	old_heard: net.Msg_Hello
	testing.expect(t, old_bytes != nil && net.mach_parse_message(.Hello, old_bytes, &old_heard))
	testing.expect_value(t, old_heard.version, u16(net.MACH_VERSION))
	testing.expect_value(t, utils.short_string_text(&old_heard.name), "A rather long Mach playe")
	testing.expect_value(t, utils.short_string_text(&old_heard.password), "secret")
	testing.expect_value(t, old_heard.primary, res.Weapon.Frag_Grenade)
	testing.expect_value(t, old_heard.secondary, res.Weapon.Knife)
	testing.expect_value(t, old_heard.token.length, u8(0))
	testing.expect(t, !old_heard.mach_extended)

	// This tree's client appends its gear, token and queue flag.
	new_bytes := net.mach_build_message(buf[:], .Hello, &hello, true)
	new_heard: net.Msg_Hello
	testing.expect(t, new_bytes != nil && net.mach_parse_message(.Hello, new_bytes, &new_heard))
	testing.expect_value(t, utils.short_string_text(&new_heard.token), "account-token")
	testing.expect_value(t, new_heard.queue_only, true)
	testing.expect(t, new_heard.mach_extended)

	// Map: old fields only, then the current extra fields in an extension wrapper.
	m := net.Msg_Map {
		round     = 7,
		map_name  = utils.short_string(64, "ctf_Ash"),
		limit     = 10,
		art       = 1,
		mode      = .Deathmatch,
		grenades  = 1,
		guns_off  = {.Shuriken, .Lightsaber},
		rope      = true,
		downroll  = true,
		time_left = 123,
	}
	utils.short_string_set(&m.hostname, "Mach server")
	map_bytes := net.mach_build_message(buf[:], .Map, &m, true)
	map_heard: net.Msg_Map
	testing.expect(t, map_bytes != nil && net.mach_parse_message(.Map, map_bytes, &map_heard))
	testing.expect_value(t, map_heard.round, u16(7))
	testing.expect_value(t, map_heard.mode, game.Game_Mode.CTF) // not on the old wire
	testing.expect_value(t, map_heard.grenades, u8(2))
	testing.expect_value(t, utils.short_string_text(&map_heard.hostname), "Mach server")

	target: [net.MTU]u8
	nms := net.mach_to_nms_message(.Map, map_bytes, target[:])
	testing.expect(t, nms != nil)
	nms_map: net.Msg_Map
	b := net.buffer_reader(nms)
	kind: net.Msg_Kind
	net.msg_kind(&b, &kind)
	net.msg_map(&b, &nms_map)
	testing.expect(t, net.buffer_done(&b))
	testing.expect_value(t, kind, net.Msg_Kind.Map)
	testing.expect_value(t, nms_map.round, u16(7))
	testing.expect_value(t, nms_map.limit, u16(10))
	testing.expect_value(t, nms_map.art, u8(1))
}

@(test)
mach_weapons_map_by_old_number :: proc(t: ^testing.T) {
	weapons := res.GATHER_WEAPONS
	weapons[.Frag_Grenade].damage = 1111
	weapons[.Thrown_Knife].damage = 2222
	weapons[.Shuriken].damage = 3333
	weapons[.Knife].damage = 4444
	m := net.Msg_Weapons{weapons = weapons}
	buf: [net.MTU]u8
	bytes := net.mach_build_message(buf[:], .Weapons, &m, true)
	heard: net.Msg_Weapons
	testing.expect(t, bytes != nil && net.mach_parse_message(.Weapons, bytes, &heard))
	testing.expect_value(t, heard.weapons[.Frag_Grenade].damage, f32(1111))
	testing.expect_value(t, heard.weapons[.Thrown_Knife].damage, f32(2222))
	testing.expect_value(t, heard.weapons[.Knife].damage, f32(4444))
	// The shuriken isn't on the old wire; a client gets the knife's stats for it, unused.
	testing.expect_value(t, heard.weapons[.Shuriken].damage, f32(4444))
}

@(test)
mach_extension_wrapper :: proc(t: ^testing.T) {
	state := net.Msg_Gather_State{phase = .Idle, queue_count = 3, queued = true}
	inner_buf: [net.MTU]u8
	inner := net.build(inner_buf[:], .Gather_State, net.msg_gather_state, &state)
	testing.expect(t, inner != nil)
	outer_buf: [net.MTU]u8
	wrapped := net.mach_wrap_extension(outer_buf[:], inner)
	testing.expect(t, wrapped != nil && wrapped[0] == 0)
	testing.expect(t, len(wrapped) == len(inner) + 1)
	unwrapped := net.mach_unwrap_extension(wrapped)
	testing.expect_value(t, len(unwrapped), len(inner))
	// An old v0.14.0 reader sees kind 0, which it treats as Invalid and drops.
	b := net.buffer_reader(wrapped)
	raw: u32
	net.net_bits(&b, &raw, 4)
	testing.expect_value(t, raw, u32(0))
}

	// A game with two soldiers, moved about a little.
@(private = "file")
mach_game :: proc(authority: bool) -> ^game.Game {
	g := new(game.Game)
	settings := game.DEFAULT_GAME_SETTINGS
	settings.weapons = res.GATHER_WEAPONS
	assert(game.game_init(g, settings, authority))
	assert(game.game_start_round(g, "ctf_Ash", seed = 7))
	return g
}

@(private = "file")
mach_run :: proc(g: ^game.Game, ticks: int) {
	for _ in 0 ..< ticks {
		commands: [game.MAX_PLAYERS]game.Command
		for i in 0 ..< 2 {
			commands[i] = {sequence = g.world.tick + 1, aim = g.world.soldiers[1 - i].body.pos}
		}
		game.game_tick(g, &commands)
	}
}

@(test)
mach_streams_roundtrip :: proc(t: ^testing.T) {
	server := mach_game(true)
	client := mach_game(false)
	defer {
		game.game_destroy(server)
		game.game_destroy(client)
		free(server)
		free(client)
	}
	server.world.soldiers[0].loadout = {.Desert_Eagles, .Knife, .Jets}
	game.soldier_place(server, 0, .Alpha, remote = true)
	game.soldier_place(server, 1, .Bravo, remote = false)
	server.world.soldiers[0].arsenal.primary.weapon = .Frag_Grenade
	mach_run(server, 120)

	words: net.Wire_Queue
	net.wire_queue_init(&words)
	streams := new([game.MAX_PLAYERS]net.Server_Stream)
	defer free(streams)
	net.server_stream_init(&streams[0], 1, .Mach)
	names: [game.MAX_PLAYERS]net.Name
	names[0] = utils.short_string(net.NAME_LEN, "Mach Tester")
	names[1] = utils.short_string(net.NAME_LEN, "Mach Bot")

	client_stream: net.Client_Stream
	net.client_stream_init(&client_stream, .Mach)
	defer net.client_stream_destroy(&client_stream)
	net.client_stream_reset(&client_stream, 1)

	buf: [net.MTU]u8
	for tick in 0 ..< 4 {
		mach_run(server, 1)
		net.wire_collect(&words, &server.output, server.world.tick - 1, nil)
		snapshot := net.server_stream_snapshot(&streams[0], server, 0, &words, &names, buf[:])
		testing.expectf(t, snapshot != nil, "Mach snapshot %d fits", tick)
		testing.expect(t, net.client_stream_hear(&client_stream, client, 0, snapshot), "the client reads the Mach snapshot")
		net.client_stream_begin_tick(&client_stream, client, 0, 0)
		mach_run(client, 1)
		state := net.client_stream_state(&client_stream, &client.world.soldiers[0], buf[:])
		testing.expect(t, state != nil, "a Mach state fits")
		testing.expect(t, net.server_stream_receive(&streams[0], server, 0, state, &words), "the server reads the Mach state")
		testing.expect_value(t, client_stream.stats.dropped, u32(0))
		testing.expect_value(t, streams[0].stats.dropped, u32(0))
	}
	testing.expect_value(t, utils.short_string_text(&client_stream.names[1]), "Mach Bot")
	testing.expect(t, client.world.soldiers[1].active, "the other soldier came over Mach")
	// A weapon beyond v0.14.0's sixteen is never on the old wire.
	testing.expect(t, server.world.soldiers[0].arsenal.primary.weapon == client.world.soldiers[0].arsenal.primary.weapon, "weapon numbers mapped both ways")
}

@(test)
mach_words_roundtrip :: proc(t: ^testing.T) {
	q: net.Wire_Queue
	net.wire_queue_init(&q)
	shot := game.Shot{owner = 0, weapon = .Frag_Grenade, pos = {1, 2}, velocity = {3, 4}, damage = 5, number = 9}
	end := game.Shot_End{owner = 0, shot = 9, weapon = .Frag_Grenade, pos = {7, 8}, target = 1}
	damage := game.Ruling(game.Damage{attacker = 0, target = 1, weapon = .AK74, amount = 40, part = 2})
	kill := game.Ruling(game.Kill{killer = 0, target = 1, weapon = .AK74, pos = {1, 1}, part = 3})
	net.wire_push(&q, shot, 100)
	net.wire_push(&q, end, 110)
	net.wire_push(&q, damage, 111)
	net.wire_push(&q, kill, 112)

	buf: [net.MTU]u8
	b := net.buffer_writer(buf[:])
	net.wire_write(&b, &q, 0, nil, net.WIRE_PER_PACKET, .Mach)
	testing.expect(t, net.buffer_ok(&b), "the Mach words fit")
	bytes := net.buffer_written(&b)

	p: net.Wire_Pending
	rb := net.buffer_reader(bytes)
	net.wire_read_pending(&rb, &p, .Mach)
	testing.expect(t, net.buffer_done(&rb), "the Mach words read whole")
	testing.expect_value(t, int(p.received), 4)
	got_shot, is_shot := p.items[1 % net.WIRE_PENDING].word.(game.Shot)
	testing.expect(t, is_shot)
	testing.expect_value(t, got_shot.weapon, res.Weapon.Frag_Grenade)
	testing.expect_value(t, got_shot.number, u32(9))
	got_end, is_end := p.items[2 % net.WIRE_PENDING].word.(game.Shot_End)
	testing.expect(t, is_end)
	testing.expect_value(t, got_end.owner, game.Soldier_Id(0))
	got_damage, is_ruling := p.items[3 % net.WIRE_PENDING].word.(game.Ruling)
	_, is_damage := got_damage.(game.Damage)
	testing.expect(t, is_ruling && is_damage)
	got_kill, is_ruling2 := p.items[4 % net.WIRE_PENDING].word.(game.Ruling)
	_, is_kill := got_kill.(game.Kill)
	testing.expect(t, is_ruling2 && is_kill)
	fmt.printfln("a Mach snapshot's words: %d bytes", len(bytes))
}
