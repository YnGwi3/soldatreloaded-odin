package network_test

// The wire, round-tripped: the bits, the soldier's halves whole and as deltas, every
// kind of word, the messages, and the two streams between a server's game and a
// client's over no line at all.
//
//   odin test tests/network

import "core:fmt"
import "core:testing"

import sa "core:container/small_array"

import "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"

@(test)
tables :: proc(t: ^testing.T) {
	testing.expect(t, len(net.SOLDIER_OWNED_FIELDS) >= 30, "the owned half has its fields")
	testing.expect(t, len(net.SOLDIER_SERVED_FIELDS) > 25, "the served half has its fields")
	testing.expect_value(t, len(net.SOLDIER_LOADOUT_FIELDS), 3) // the primary, the secondary and the gear
	testing.expect(t, len(net.THING_FIELDS) > 20, "a thing has its fields")
	testing.expect_value(t, len(net.LOOK_FIELDS), 11) // built-in look plus the native POA hair library selection
	for f in net.SOLDIER_OWNED_FIELDS {
		for g in net.SOLDIER_SERVED_FIELDS {
			testing.expectf(t, f.name != g.name, "%s is in both halves", f.name)
		}
	}
}

@(test)
bits :: proc(t: ^testing.T) {
	buf: [64]u8
	b := net.buffer_writer(buf[:])
	u, s, f, r := u32(0x2A), i32(-7), f32(1.5), u32(5)
	name := utils.short_string(net.NAME_LEN, "Major")
	bit := true
	net.net_bits(&b, &u, 7)
	net.net_signed(&b, &s, 5)
	net.net_f32(&b, &f)
	net.net_range(&b, &r, 6)
	net.net_bool(&b, &bit)
	net.net_string(&b, &name)
	testing.expect(t, net.buffer_ok(&b))
	written := net.buffer_written(&b)

	b = net.buffer_reader(written)
	u2, r2: u32
	s2: i32
	f2: f32
	name2: net.Name
	bit2: bool
	net.net_bits(&b, &u2, 7)
	net.net_signed(&b, &s2, 5)
	net.net_f32(&b, &f2)
	net.net_range(&b, &r2, 6)
	net.net_bool(&b, &bit2)
	net.net_string(&b, &name2)
	testing.expect(t, net.buffer_done(&b))
	testing.expect_value(t, u2, u)
	testing.expect_value(t, s2, s)
	testing.expect_value(t, f2, f)
	testing.expect_value(t, r2, r)
	testing.expect_value(t, bit2, bit)
	testing.expect_value(t, utils.short_string_text(&name2), "Major")

	// a value that doesn't fit its width goes bad in the writer
	b = net.buffer_writer(buf[:])
	too_big := u32(200)
	net.net_bits(&b, &too_big, 7)
	testing.expect(t, !net.buffer_ok(&b), "200 doesn't fit 7 bits")
}

// A game with two soldiers in it, moved about a little so their state is nothing like
// zero.
@(private = "file")
make_game :: proc(authority: bool) -> ^game.Game {
	g := new(game.Game)
	settings := game.DEFAULT_GAME_SETTINGS
	assert(game.game_init(g, settings, authority))
	assert(game.game_start_round(g, "ctf_Ash", seed = 7))
	return g
}

@(private = "file")
place :: proc(g: ^game.Game, slot: int, team: res.Team) {
	game.apply_ruling(&g.world, &g.resources, game.Respawn{
		target    = game.Soldier_Id(slot),
		life      = 1,
		team      = team,
		primary   = .AK74,
		secondary = .Knife,
		pos       = game.spawn_point(g.world.polymap, team, &g.world.rng),
	})
}

// The server's word of a placing heard after the snapshot made it: the soldier keeps the
// weapon picked since; a placing not yet made is made with the word's, unless I chose
// another loadout since, which the word, sent before the server heard it, lags behind.
@(test)
respawn_heard_late :: proc(t: ^testing.T) {
	g := make_game(authority = false)
	defer {game.game_destroy(g); free(g)}
	place(g, 0, .Alpha)
	me := &g.world.soldiers[0]
	run(g, 30, {.Right})
	me.arsenal.primary = game.weapon_state(&g.resources, .MP5) // picked in the weapons menu
	late := game.Respawn{target = 0, life = 1, team = .Alpha, primary = .Punch, secondary = .Knife, pos = game.spawn_point(g.world.polymap, .Alpha, &g.world.rng)}
	game.world_hear(&g.world, game.Ruling(late), g.world.tick)
	run(g, 1, {})
	testing.expect_value(t, me.arsenal.primary.weapon, res.Weapon.MP5)

	// a placing not yet made, with the loadout I chose: made with the word's
	me.loadout = {primary = .Punch, secondary = .Knife}
	next := late
	next.life = 2
	game.world_hear(&g.world, game.Ruling(next), g.world.tick)
	run(g, 1, {})
	testing.expect_value(t, me.vitals.life, 2)
	testing.expect_value(t, me.arsenal.primary.weapon, res.Weapon.Punch)

	// dead, I pick the Minigun; the server, not yet told, places me with the AK-74 before:
	// my pick arms the life, and is my loadout, for the next state to carry to the server
	game.world_ask_kill(&g.world, 0, false)
	run(g, 2, {})
	me.loadout = {primary = .Minigun, secondary = .Knife}
	raced := next
	raced.life = me.vitals.life + 1
	raced.primary = .AK74
	game.world_hear(&g.world, game.Ruling(raced), g.world.tick)
	run(g, 1, {})
	testing.expect_value(t, me.vitals.life, raced.life)
	testing.expect_value(t, me.arsenal.primary.weapon, res.Weapon.Minigun)
	testing.expect_value(t, me.loadout.primary, res.Weapon.Minigun)
}

@(private = "file")
run :: proc(g: ^game.Game, ticks: int, buttons: game.Buttons) {
	for _ in 0 ..< ticks {
		commands: [game.MAX_PLAYERS]game.Command
		for i in 0 ..< 2 {
			commands[i] = {sequence = g.world.tick + 1, buttons = buttons, aim = g.world.soldiers[1 - i].body.pos}
		}
		game.game_tick(g, &commands)
	}
}

// The dead come back in waves, as in OpenSoldat's team games: with three players, two
// seconds apart, each death waiting two seconds besides, so two dying in one wave come
// back together; with two players, two seconds and a tick, every death alike.
@(test)
wave_respawn :: proc(t: ^testing.T) {
	g := make_game(authority = true)
	defer {game.game_destroy(g); free(g)}
	place(g, 0, .Alpha)
	place(g, 1, .Bravo)
	place(g, 2, .Alpha)
	for g.world.wave != 100 do run(g, 1, {})
	testing.expect_value(t, kill(g, 0), 100 + 120)
	run(g, 30, {})
	testing.expect_value(t, kill(g, 1), 69 + 120)
	ticks := 0
	for g.world.soldiers[0].vitals.dead && ticks < 300 {
		testing.expect(t, g.world.soldiers[1].vitals.dead, "the second death is not back before the first")
		run(g, 1, {})
		ticks += 1
	}
	testing.expect(t, !g.world.soldiers[0].vitals.dead && !g.world.soldiers[1].vitals.dead, "both are back, in the same tick")

	// two players: no waves, once the wave running has run out
	g.world.soldiers[2].active = false
	wave := g.world.wave
	testing.expect_value(t, kill(g, 0), wave + 120)
	for g.world.wave != 1 do run(g, 1, {})
	run(g, 300, {})
	testing.expect_value(t, kill(g, 0), 1 + 120)
	run(g, 17, {})
	testing.expect_value(t, kill(g, 1), 1 + 120)
}

// A /kill (full_wave) waits the whole longest wave by itself: it does not join the wave
// running, nor move it or anyone else's wait. A death in the same tick still takes the
// running wave and the minimum.
@(test)
kill_full_wave_alone :: proc(t: ^testing.T) {
	g := make_game(authority = true)
	defer {game.game_destroy(g); free(g)}
	place(g, 0, .Alpha)
	place(g, 1, .Bravo)
	place(g, 2, .Alpha)
	for g.world.wave != 100 do run(g, 1, {})
	game.world_ask_kill(&g.world, 0, false) // an ordinary death: the running wave
	game.world_ask_kill(&g.world, 1, false, full_wave = true) // /kill
	run(g, 1, {})
	waits: [game.MAX_PLAYERS]i32
	for ruling in sa.slice(&g.output.rulings) {
		if k, is_kill := ruling.(game.Kill); is_kill do waits[k.target] = k.respawn
	}
	testing.expect_value(t, waits[0], 100 + g.world.rules.respawn_min_wave)
	testing.expect_value(t, waits[1], g.world.rules.respawn_max_wave)
	testing.expect_value(t, g.world.wave, 99) // the wave the others keep
	testing.expect_value(t, g.world.soldiers[0].vitals.respawn_counter, 99 + g.world.rules.respawn_min_wave)
	testing.expect_value(t, g.world.soldiers[1].vitals.respawn_counter, g.world.rules.respawn_max_wave - 1)
	testing.expect_value(t, g.world.soldiers[2].vitals.respawn_counter, 0) // untouched
}

// Kills a soldier, by its own hand, and tells how long the ruling has it wait.
@(private = "file")
kill :: proc(g: ^game.Game, id: game.Soldier_Id) -> i32 {
	game.world_ask_kill(&g.world, id, false)
	run(g, 1, {})
	for ruling in sa.slice(&g.output.rulings) {
		if k, is_kill := ruling.(game.Kill); is_kill && k.target == id do return k.respawn
	}
	return -1
}

@(test)
soldier_halves :: proc(t: ^testing.T) {
	g := make_game(true)
	defer {game.game_destroy(g); free(g)}
	place(g, 0, .Alpha)
	place(g, 1, .Bravo)
	run(g, 40, {.Right, .Jet, .Fire})
	soldier := &g.world.soldiers[0]

	// whole
	buf: [4096]u8
	soldier.controls.glide_roll_dir = -1
	soldier.controls.glide_roll_used = true
	b := net.buffer_writer(buf[:])
	net.fields_serialize(&b, net.SOLDIER_OWNED_FIELDS, soldier, nil)
	net.fields_serialize(&b, net.SOLDIER_SERVED_FIELDS, soldier, nil)
	testing.expect(t, net.buffer_ok(&b), "a soldier fits its widths")
	fmt.printfln("a soldier whole: %d bytes", net.buffer_bytes(&b))
	heard: game.Soldier
	b = net.buffer_reader(net.buffer_written(&b))
	net.fields_serialize(&b, net.SOLDIER_OWNED_FIELDS, &heard, nil)
	net.fields_serialize(&b, net.SOLDIER_SERVED_FIELDS, &heard, nil)
	testing.expect(t, net.buffer_done(&b))
	testing.expect(t, net.fields_equal(net.SOLDIER_OWNED_FIELDS, &heard, soldier), "the owned half came through")
	testing.expect(t, net.fields_equal(net.SOLDIER_SERVED_FIELDS, &heard, soldier), "the served half came through")
	testing.expect_value(t, heard.body.pos, soldier.body.pos)
	testing.expect_value(t, heard.rng, soldier.rng)
	testing.expect_value(t, heard.pose.legs.id, soldier.pose.legs.id)
	testing.expect_value(t, heard.controls.glide_roll_dir, i8(-1))
	testing.expect_value(t, heard.controls.glide_roll_used, true)

	// a delta against the tick before: a few fields, far fewer bytes
	before := soldier^
	run(g, 1, {.Right, .Jet})
	b = net.buffer_writer(buf[:])
	net.fields_serialize(&b, net.SOLDIER_OWNED_FIELDS, soldier, &before)
	delta_bytes := net.buffer_bytes(&b)
	fmt.printfln("a tick's delta: %d bytes", delta_bytes)
	testing.expect(t, delta_bytes < 60, "a delta is small")
	heard = before
	b = net.buffer_reader(net.buffer_written(&b))
	net.fields_serialize(&b, net.SOLDIER_OWNED_FIELDS, &heard, &before)
	testing.expect(t, net.buffer_done(&b))
	testing.expect(t, net.fields_equal(net.SOLDIER_OWNED_FIELDS, &heard, soldier), "the delta lands on its base")
}

@(test)
words :: proc(t: ^testing.T) {
	words := [?]game.Word {
		game.Shot{owner = 3, weapon = .Barrett, pos = {1, 2}, velocity = {3, -4}, damage = 5.5, number = 77},
		game.Gun_Drop{owner = 1, weapon = .M79, ammo = 1, pos = {10, 20}, impact = {0.5, 0.25}, thrown = true},
		game.Flag_Throw{soldier = 9},
		game.Shot_End{owner = 2, shot = 12, weapon = .Frag_Grenade, pos = {5, 6}, blast = .Frag},
		game.Shot_End{owner = 2, shot = 13, weapon = .Thrown_Knife, pos = {5, 6}, blast = nil, target = 4},
		game.Ruling(game.Damage{attacker = 1, target = 2, weapon = .AK74, amount = 12.5, part = 3}),
		game.Ruling(game.Kill{killer = 1, target = 2, weapon = .Knife, pos = {7, 8}, part = 2, impact = {1, 1}, fire = 3, distance = 99, airtime = 30, ricochets = 1, respawn = 150, kills = 12}),
		game.Ruling(game.Respawn{target = 4, life = 2, team = .Bravo, primary = .Spas12, secondary = .LAW, pos = {100, 200}}),
		game.Ruling(game.Gun_Drop{owner = 1, weapon = .Minigun, ammo = 50, pos = {1, 1}}),
		game.Ruling(game.Knife_Land{owner = 5, pos = {2, 2}}),
		game.Ruling(game.Flag_Throw{soldier = 6}),
		game.Ruling(game.Flag_Grab{soldier = 7, flag = 1}),
		game.Ruling(game.Flag_Return{flag = 0, returner = nil}),
		game.Ruling(game.Flag_Return{flag = 1, returner = 8}),
		game.Ruling(game.Flag_Capture{soldier = 9, flag = 0}),
		game.Ruling(game.Pickup{soldier = 1, thing = 5, kind = .Weapon, weapon = .Ruger77, ammo = 4}),
		game.Ruling(game.Thing_Respawn{thing = 9}),
	}
	for word in words {
		buf: [256]u8
		b := net.buffer_writer(buf[:])
		w := word
		net.net_word(&b, &w)
		testing.expectf(t, net.buffer_ok(&b), "%v writes", word)
		heard: game.Word
		b = net.buffer_reader(net.buffer_written(&b))
		net.net_word(&b, &heard)
		testing.expectf(t, net.buffer_done(&b), "%v reads", word)
		testing.expectf(t, heard == word, "%v came back as %v", word, heard)
	}

	// nothing is bad on the wire
	buf: [16]u8
	b := net.buffer_writer(buf[:])
	none: game.Word
	net.net_word(&b, &none)
	testing.expect(t, !net.buffer_ok(&b))
}

@(test)
messages :: proc(t: ^testing.T) {
	buf: [net.MTU]u8
	hello := net.Msg_Hello{version = net.VERSION, name = utils.short_string(net.NAME_LEN, "Tester"), primary = .MP5, secondary = .Chainsaw, queue_only = true}
	hello.look.shirt = {1, 2, 3, 4}
	hello.look.gostek = .Waifu
	bytes := net.build(buf[:], .Hello, net.msg_hello, &hello)
	testing.expect(t, bytes != nil)
	b := net.buffer_reader(bytes)
	kind: net.Msg_Kind
	heard: net.Msg_Hello
	net.msg_kind(&b, &kind)
	net.msg_hello(&b, &heard)
	testing.expect(t, net.buffer_done(&b))
	testing.expect_value(t, kind, net.Msg_Kind.Hello)
	testing.expect_value(t, heard, hello)

	chat := net.Msg_Chat{slot = nil, kind = .Script, color = {9, 8, 7, 255}, text = utils.short_string(128, "hello there")}
	bytes = net.build(buf[:], .Chat, net.msg_chat, &chat)
	b = net.buffer_reader(bytes)
	heard_chat: net.Msg_Chat
	net.msg_kind(&b, &kind)
	net.msg_chat(&b, &heard_chat)
	testing.expect(t, net.buffer_done(&b))
	testing.expect_value(t, heard_chat, chat)

	pause := net.Msg_Pause{paused = true, by_slot = 2, by_name = utils.short_string(net.NAME_LEN, "PauseOwner"), resume_seconds = 4, auto_resume_seconds = 5}
	bytes = net.build(buf[:], .Pause, net.msg_pause, &pause)
	b = net.buffer_reader(bytes)
	heard_pause: net.Msg_Pause
	net.msg_kind(&b, &kind)
	net.msg_pause(&b, &heard_pause)
	testing.expect(t, net.buffer_done(&b))
	testing.expect_value(t, heard_pause, pause)

	// a script's texts: in the world, and on the screen with a clock
	texts := [2]net.Msg_Text {
		{place = .World, layer = 255, text = utils.short_string(64, "Finish"), pos = {-1234.5, 678.25}, color = {0, 255, 0, 255}, scale = 0.3, seconds = 90},
		{place = .Screen, layer = 3, text = utils.short_string(64, "Time "), pos = {320, 360}, color = {255, 255, 255, 255}, scale = 0.5, clock = true, clock_from = 123456},
	}
	for &text in texts {
		bytes = net.build(buf[:], .Text, net.msg_text, &text)
		b = net.buffer_reader(bytes)
		heard_text: net.Msg_Text
		net.msg_kind(&b, &kind)
		net.msg_text(&b, &heard_text)
		testing.expect(t, net.buffer_done(&b))
		testing.expect_value(t, kind, net.Msg_Kind.Text)
		testing.expect_value(t, heard_text, text)
	}

	// a whole weapons mod goes in one message, within a packet, and comes back whole
	weapons := net.Msg_Weapons{weapons = res.GATHER_WEAPONS}
	for &stats, w in weapons.weapons {
		stats.damage = f32(w) * 10 + 0.5
		stats.fire_interval = i32(w) + 1
		stats.ammo = -i32(w)
		stats.leg_modifier = f32(w) / 4
	}
	bytes = net.build(buf[:], .Weapons, net.msg_weapons, &weapons)
	testing.expect(t, bytes != nil && len(bytes) <= net.MTU, "a full weapons mod fits a packet")
	b = net.buffer_reader(bytes)
	heard_weapons: net.Msg_Weapons
	net.msg_kind(&b, &kind)
	net.msg_weapons(&b, &heard_weapons)
	testing.expect(t, net.buffer_done(&b))
	testing.expect_value(t, kind, net.Msg_Kind.Weapons)
	testing.expect(t, heard_weapons == weapons, "the mod came through")
}

// A server and a client on the same map, the client playing soldier 0, the server
// playing a bot in 1: a snapshot goes one way, a client state the other, and each side
// has the other's word.
@(test)
streams :: proc(t: ^testing.T) {
	server := make_game(true)
	client := make_game(false)
	defer {
		game.game_destroy(server)
		game.game_destroy(client)
		free(server)
		free(client)
	}
	server.world.soldiers[0].loadout = {.Desert_Eagles, .Knife, .Jets} // a gun to fire: none picked is the fists
	game.soldier_place(server, 0, .Alpha, remote = true)
	game.soldier_place(server, 1, .Bravo, remote = false)
	run(server, 120, {.Right, .Jet}) // past the spawn protection

	words: net.Wire_Queue
	net.wire_queue_init(&words)
	streams := new([game.MAX_PLAYERS]net.Server_Stream)
	defer free(streams)
	net.server_stream_init(&streams[0], 1)
	names: [game.MAX_PLAYERS]net.Name
	names[0] = utils.short_string(net.NAME_LEN, "Tester")
	names[1] = utils.short_string(net.NAME_LEN, "Admiral")

	client_stream: net.Client_Stream
	net.client_stream_init(&client_stream)
	defer net.client_stream_destroy(&client_stream)
	net.client_stream_reset(&client_stream, 1)

	// a few ticks of snapshots: the first whole, the rest deltas against what the client
	// acknowledged in its states
	buf: [net.MTU]u8
	for tick in 0 ..< 5 {
		run(server, 1, {.Right, .Jet})
		net.wire_collect(&words, &server.output, server.world.tick - 1, nil)
		snapshot := net.server_stream_snapshot(&streams[0], server, 0, &words, &names, buf[:])
		testing.expect(t, snapshot != nil, "a snapshot fits")
		if tick == 0 do fmt.printfln("the first snapshot: %d bytes", len(snapshot))
		testing.expect(t, net.client_stream_hear(&client_stream, client, 0, snapshot), "the client reads it")
		net.client_stream_begin_tick(&client_stream, client, 0, 0)
		if tick < 4 do run(client, 1, {}) // the client's clock, in step with the server's

		state := net.client_stream_state(&client_stream, &client.world.soldiers[0], buf[:])
		testing.expect(t, state != nil, "a state fits")
		testing.expect(t, net.server_stream_receive(&streams[0], server, 0, state, &words), "the server reads it")
	}
	testing.expect(t, streams[0].ack != 0, "the server knows what the client has")
	testing.expect_value(t, client_stream.applied, server.world.tick)
	testing.expect_value(t, client.world.tick, server.world.tick)
	testing.expect_value(t, utils.short_string_text(&client_stream.names[1]), "Admiral")

	// the bot's soldier as the server has it, on the client; the client's own soldier
	// placed by the server's word (its first life)
	bot_server, bot_client := &server.world.soldiers[1], &client.world.soldiers[1]
	testing.expect(t, net.fields_equal(net.SOLDIER_SERVED_FIELDS, bot_client, bot_server), "the bot's served half")
	testing.expect(t, net.fields_equal(net.SOLDIER_OWNED_FIELDS, bot_client, bot_server), "the bot's owned half")
	testing.expect(t, bot_client.remote, "the bot is heard of, not played, on the client")
	me := &client.world.soldiers[0]
	testing.expect(t, me.active && me.vitals.life == server.world.soldiers[0].vitals.life, "I was placed")
	testing.expect(t, client.world.things[0].kind == server.world.things[0].kind, "the things came")
	testing.expect(t, client.round == server.round, "the round came")

	// the client's word of its soldier reached the server
	testing.expect(t, net.fields_equal(net.SOLDIER_OWNED_FIELDS, &server.world.soldiers[0], me), "my owned half on the server")

	// a shot the client fires reaches the server, which relays it; a ruling the server
	// makes reaches the client in the tick of its frame
	run(client, 1, {.Fire})
	net.client_stream_collect(&client_stream, client, 0)
	fired := 0
	for event in sa.slice(&client.output.events) {
		if _, is_shot := event.(game.Shot_Fired); is_shot do fired += 1
	}
	testing.expect(t, fired > 0, "the client fired")
	state := net.client_stream_state(&client_stream, me, buf[:])
	testing.expect(t, net.server_stream_receive(&streams[0], server, 0, state, &words))
	testing.expect_value(t, int(sa.len(server.world.heard)), fired)
	testing.expect_value(t, int(words.next - 1 - (words.first - 1)) >= fired, true)

	// a corpse is the client's own, as the original never corrects one: begun from the
	// served half alone (no word of the kill heard), it lies where the corpse here has it,
	// and no word of the server's moves it or shows as a correction
	bot_server.vitals.dead = true
	bot_server.vitals.death = {pos = bot_server.body.pos}
	bot_server.vitals.respawn_counter = 600
	corpse_blend: f32
	for tick in 0 ..< 20 {
		run(server, 1, {})
		net.wire_collect(&words, &server.output, server.world.tick - 1, nil)
		snapshot := net.server_stream_snapshot(&streams[0], server, 0, &words, &names, buf[:])
		testing.expect(t, net.client_stream_hear(&client_stream, client, 0, snapshot), "the client reads it")
		net.client_stream_begin_tick(&client_stream, client, 0, 0)
		corpse_blend = max(corpse_blend, utils.length(client_stream.blend[1]))
		run(client, 1, {})
		if tick == 0 {
			body := &client.world.corpses[1]
			testing.expect(t, bot_client.vitals.dead && body.active, "the bot killed lies as a corpse here, begun from the served half")
			for k in 0 ..< game.CORPSE_POINTS {
				body.points[k].x += 40
				body.old_points[k].x += 40
			}
		}
	}
	testing.expect(t, bot_client.vitals.dead && corpse_blend == 0 && abs(bot_client.body.pos.x - bot_server.body.pos.x) > 30,
		fmt.tprintf("the server's word of the corpse neither moves it nor corrects the picture (%.1f here, %.1f there, %.1f blended at most)",
			bot_client.body.pos.x, bot_server.body.pos.x, corpse_blend))
}

// A round's placings, as a client with a long round trip sees them: the snapshot places
// everyone before the server's word of it comes. Each placing is shown once, where the
// snapshot made it, and the word, come late, neither shows it again nor puts the soldier
// back at its spawn, which it has left.
@(test)
placing_shown_once :: proc(t: ^testing.T) {
	server := make_game(true)
	client := make_game(false)
	defer {
		game.game_destroy(server)
		game.game_destroy(client)
		free(server)
		free(client)
	}
	game.soldier_place(server, 0, .Alpha, remote = true)
	game.soldier_place(server, 1, .Bravo, remote = false)
	run(server, 1, {})
	placings := server.output // the words of the placings, held back for now
	placed_at := server.world.tick - 1
	spawn := server.world.soldiers[0].body.pos

	words, none: net.Wire_Queue
	net.wire_queue_init(&words)
	net.wire_queue_init(&none)
	streams := new([game.MAX_PLAYERS]net.Server_Stream)
	defer free(streams)
	net.server_stream_init(&streams[0], 1)
	names: [game.MAX_PLAYERS]net.Name
	client_stream: net.Client_Stream
	net.client_stream_init(&client_stream)
	defer net.client_stream_destroy(&client_stream)
	net.client_stream_reset(&client_stream, 1)

	shown: [2]int
	buf: [net.MTU]u8
	me := &client.world.soldiers[0]
	walked: f32
	for tick in 0 ..< 40 {
		late := tick == 30
		if late do walked = me.body.pos.x
		if late do net.wire_collect(&words, &placings, placed_at, nil)
		snapshot := net.server_stream_snapshot(&streams[0], server, 0, &words if tick >= 30 else &none, &names, buf[:])
		testing.expect(t, net.client_stream_hear(&client_stream, client, 0, snapshot), "the client reads it")
		net.client_stream_begin_tick(&client_stream, client, 0, 0)
		run(client, 1, {.Right})
		run(server, 1, {})
		if tick >= 20 { // my states, which the server's deltas build on: room for its words
			state := net.client_stream_state(&client_stream, me, buf[:])
			net.server_stream_receive(&streams[0], server, 0, state, &words)
		}
		for ruling in sa.slice(&client.output.rulings) {
			if respawn, is_respawn := ruling.(game.Respawn); is_respawn && respawn.target <= 1 do shown[respawn.target] += 1
		}
		if late do testing.expect(t, client_stream.pending.applied != 0, "the late word was heard")
	}
	testing.expect(t, me.active && me.vitals.life == 1, "I was placed")
	testing.expect_value(t, shown, [2]int{1, 1})
	testing.expectf(t, walked - spawn.x > 5 && me.body.pos.x > walked, "I walk on from where I had walked to, not from the spawn (%.1f, then %.1f, from it)", walked - spawn.x, me.body.pos.x - spawn.x)
}

// A snapshot with everyone in it whole (a join, a new round), too much for one datagram:
// the server's words go in it, the farthest soldiers held back for them, so the round's
// placings come with the soldiers they place and not a round trip after.
@(test)
words_before_far_soldiers :: proc(t: ^testing.T) {
	server := make_game(true)
	defer {game.game_destroy(server); free(server)}
	for i in 0 ..< game.MAX_PLAYERS do game.soldier_place(server, game.Soldier_Id(i), .Alpha if i % 2 == 0 else .Bravo, remote = i == 0)
	run(server, 30, {.Right, .Jet})
	for i in 0 ..< game.MAX_PLAYERS do game.world_ask_kill(&server.world, game.Soldier_Id(i), false)
	run(server, 1, {})

	words: net.Wire_Queue
	net.wire_queue_init(&words)
	net.wire_collect(&words, &server.output, server.world.tick - 1, nil)
	testing.expect(t, words.next - words.first >= net.STREAM_WORDS_KEPT, "the deaths are words to send")
	streams := new([game.MAX_PLAYERS]net.Server_Stream)
	defer free(streams)
	net.server_stream_init(&streams[0], 1)
	names: [game.MAX_PLAYERS]net.Name
	for &name in names do name = utils.short_string(net.NAME_LEN, "A player with a long name")
	buf: [net.MTU]u8
	snapshot := net.server_stream_snapshot(&streams[0], server, 0, &words, &names, buf[:])
	testing.expect(t, snapshot != nil, "a snapshot fits")

	client := make_game(false)
	defer {game.game_destroy(client); free(client)}
	client_stream: net.Client_Stream
	net.client_stream_init(&client_stream)
	defer net.client_stream_destroy(&client_stream)
	net.client_stream_reset(&client_stream, 1)
	testing.expect(t, net.client_stream_hear(&client_stream, client, 0, snapshot), "the client reads it")
	held := 0
	for &frame in client_stream.snaps do for word in frame.word do held += int(word == .Same)
	testing.expect(t, held > 0, "someone was held back: everyone whole doesn't fit")
	testing.expectf(t, client_stream.pending.received >= net.STREAM_WORDS_KEPT, "the words came with them (%d)", client_stream.pending.received)
}

// Joined while the game is paused: placed with the fists, as no primary is picked yet.
// The weapons menu's pick reaches the server while the game stands, which takes no owner's
// hands then; the soldier is armed with it all the same, and not left unarmed when the
// game goes on. One with a gun keeps it.
@(test)
paused_pick_arms :: proc(t: ^testing.T) {
	server := make_game(true)
	defer {game.game_destroy(server); free(server)}
	server.world.soldiers[0].loadout = {.Punch, .Knife, .Jets} // no primary picked
	game.soldier_place(server, 0, .Alpha, remote = true)
	game.round_pause(&server.round, true)
	run(server, 1, {})
	soldier := &server.world.soldiers[0]
	testing.expect_value(t, soldier.arsenal.primary.weapon, res.Weapon.Punch)

	words: net.Wire_Queue
	net.wire_queue_init(&words)
	stream: net.Server_Stream
	net.server_stream_init(&stream, 1)
	client_stream: net.Client_Stream
	net.client_stream_init(&client_stream)
	defer net.client_stream_destroy(&client_stream)
	net.client_stream_reset(&client_stream, 1)
	mine := soldier^ // my soldier as my client has it: the menu's pick its loadout
	mine.loadout = {.AK74, .Knife, .Jets}
	buf: [net.MTU]u8
	state := net.client_stream_state(&client_stream, &mine, buf[:])
	testing.expect(t, net.server_stream_receive(&stream, server, 0, state, &words), "the server reads it")
	testing.expect_value(t, soldier.arsenal.primary.weapon, res.Weapon.AK74)
	testing.expect_value(t, soldier.arsenal.secondary.weapon, res.Weapon.Knife)

	mine.loadout = {.Minigun, .Knife, .Jets} // armed, a pick while paused waits for the next life
	state = net.client_stream_state(&client_stream, &mine, buf[:])
	testing.expect(t, net.server_stream_receive(&stream, server, 0, state, &words), "the server reads it")
	testing.expect_value(t, soldier.arsenal.primary.weapon, res.Weapon.AK74)
	testing.expect_value(t, soldier.loadout.primary, res.Weapon.Minigun)
}

// The grenades are the server's count, as OpenSoldat's: the owner's word, sent before it
// heard of the kit that filled them, doesn't empty them again (which let one player take
// two kits lying together); a throw heard from the owner takes one off.
@(test)
grenades_counted_by_server :: proc(t: ^testing.T) {
	server := make_game(true)
	client := make_game(false)
	defer {
		game.game_destroy(server)
		game.game_destroy(client)
		free(server)
		free(client)
	}
	game.soldier_place(server, 0, .Alpha, remote = true)
	run(server, 120, {}) // past the spawn protection

	words: net.Wire_Queue
	net.wire_queue_init(&words)
	streams := new([game.MAX_PLAYERS]net.Server_Stream)
	defer free(streams)
	net.server_stream_init(&streams[0], 1)
	names: [game.MAX_PLAYERS]net.Name
	client_stream: net.Client_Stream
	net.client_stream_init(&client_stream)
	defer net.client_stream_destroy(&client_stream)
	net.client_stream_reset(&client_stream, 1)

	buf: [net.MTU]u8
	for _ in 0 ..< 3 {
		run(server, 1, {})
		net.wire_collect(&words, &server.output, server.world.tick - 1, nil)
		snapshot := net.server_stream_snapshot(&streams[0], server, 0, &words, &names, buf[:])
		testing.expect(t, net.client_stream_hear(&client_stream, client, 0, snapshot), "the client reads it")
		net.client_stream_begin_tick(&client_stream, client, 0, 0)
		state := net.client_stream_state(&client_stream, &client.world.soldiers[0], buf[:])
		testing.expect(t, net.server_stream_receive(&streams[0], server, 0, state, &words), "the server reads it")
	}
	me, mine_there := &client.world.soldiers[0], &server.world.soldiers[0]
	testing.expect(t, me.active && me.vitals.life == mine_there.vitals.life, "I was placed")
	full := server.world.rules.max_grenades

	// a kit filled them there; my word still says none
	mine_there.arsenal.grenades = full
	me.arsenal.grenades = 0
	me.body.pos.x += 1
	state := net.client_stream_state(&client_stream, me, buf[:])
	testing.expect(t, net.server_stream_receive(&streams[0], server, 0, state, &words))
	testing.expect_value(t, mine_there.arsenal.grenades, full)
	testing.expect_value(t, mine_there.body.pos.x, me.body.pos.x) // the rest of my word is taken

	// my throw, heard there
	sa.push_back(&server.world.heard, game.Hearing{word = game.Shot{owner = 0, weapon = .Frag_Grenade, pos = mine_there.body.pos - {0, 20}, damage = 1}})
	run(server, 1, {})
	testing.expect_value(t, mine_there.arsenal.grenades, full - 1)

	// A gun given there is held against my word, still empty-handed, so a second lying
	// alongside isn't mine too; my word with the gun lets it go, and so does its hold
	// running out (a gun thrown straight away)
	give_gun :: proc(server: ^game.Game, streams: ^[game.MAX_PLAYERS]net.Server_Stream) {
		mine_there := &server.world.soldiers[0]
		mine_there.arsenal.primary.weapon = .AK74
		sa.clear(&server.output.rulings)
		sa.push_back(&server.output.rulings, game.Pickup{soldier = 0, kind = .Weapon, weapon = .AK74})
		net.server_stream_gifts(streams, server)
	}
	say := proc(t: ^testing.T, client_stream: ^net.Client_Stream, server: ^game.Game, streams: ^[game.MAX_PLAYERS]net.Server_Stream, words: ^net.Wire_Queue, me: ^game.Soldier, weapon: res.Weapon) {
		buf: [net.MTU]u8
		me.arsenal.primary.weapon = weapon
		state := net.client_stream_state(client_stream, me, buf[:])
		testing.expect(t, net.server_stream_receive(&streams[0], server, 0, state, words))
	}
	give_gun(server, streams)
	say(t, &client_stream, server, streams, &words, me, .Punch)
	testing.expect_value(t, mine_there.arsenal.primary.weapon, res.Weapon.AK74)
	say(t, &client_stream, server, streams, &words, me, .AK74)
	say(t, &client_stream, server, streams, &words, me, .Punch) // thrown, once mine
	testing.expect_value(t, mine_there.arsenal.primary.weapon, res.Weapon.Punch)

	give_gun(server, streams)
	run(server, net.GUN_GIVEN_HOLD + 1, {})
	say(t, &client_stream, server, streams, &words, me, .Punch)
	testing.expect_value(t, mine_there.arsenal.primary.weapon, res.Weapon.Punch)
}

// The lobby's list: an address and a port a line; what isn't one is passed over, and no
// more are read than there is room for.
@(test)
lobby_list :: proc(t: ^testing.T) {
	text := "1.2.3.4:23073\r\nnot an address\n256.1.1.1:23073\n10.0.0.1:0\n10.0.0.1:65536\n10.0.0.2\n192.168.1.20:40000\n"
	list: [8]net.Query_Address
	count := net.query_parse_list(text, list[:])
	testing.expect_value(t, count, 2)
	testing.expect_value(t, utils.short_string_text(&list[0].ip), "1.2.3.4")
	testing.expect_value(t, list[0].port, u16(23073))
	testing.expect_value(t, utils.short_string_text(&list[1].ip), "192.168.1.20")
	testing.expect_value(t, list[1].port, u16(40000))
	testing.expect_value(t, net.query_parse_list(text, list[:1]), 1)
}

// The query's reply, byte for byte the golden one the lobby tests (soldatreloaded-lobby,
// internal/query/query_test.go) and the C game's: a layout that drifts fails here before
// the lobby refuses the server. A name past what the lobby reads is cut to it.
@(test)
query_golden :: proc(t: ^testing.T) {
	golden := [?]u8{
		0xFF, 0xFF, 0xFF, 0xFF, 'B', 'S', 'R', 'i',
		0x4D, 0x00, 0x00, 0x00, // nonce 77
		0x09, 0x00, // protocol 9
		3, 2, 32, 1, 1, // players, bots, max, CTF, password
		14, 'Y', 'e', ' ', 'O', 'l', 'd', 'e', ' ', 'S', 'e', 'r', 'v', 'e', 'r',
		7, 'c', 't', 'f', '_', 'A', 's', 'h',
	}
	info := net.Server_Info {
		protocol    = 9,
		players     = 3,
		bots        = 2,
		max_players = 32,
		mode        = net.QUERY_MODE_CTF,
		password    = true,
		hostname    = utils.short_string(net.NAME_LEN, "Ye Olde Server"),
		map_name    = utils.short_string(64, "ctf_Ash"),
	}
	out: [net.QUERY_REPLY_MAX]u8
	reply := net.query_write_reply(out[:], 77, &info)
	testing.expectf(t, string(reply) == string(golden[:]), "the reply is the golden bytes: %v", reply)

	read, ok := net.query_read_reply(golden[:], 77)
	testing.expect(t, ok, "the golden reply reads")
	testing.expect_value(t, read.protocol, u16(9))
	testing.expect_value(t, utils.short_string_text(&read.hostname), "Ye Olde Server")
	testing.expect_value(t, utils.short_string_text(&read.map_name), "ctf_Ash")
	testing.expect(t, read.password && read.mode == net.QUERY_MODE_CTF, "with its password and its mode")
	_, other := net.query_read_reply(golden[:], 78)
	testing.expect(t, !other, "not as the answer to another request")
	_, short := net.query_read_reply(golden[:len(golden) - 1], 77)
	testing.expect(t, !short, "not cut short")

	// a hostname of 24 is cut to the lobby's 23, and the map to its 63
	long := info
	long.hostname = utils.short_string(net.NAME_LEN, "ABCDEFGHIJKLMNOPQRSTUVWX")
	long.map_name = utils.short_string(64, "ctf_ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHI")
	reply = net.query_write_reply(out[:], 77, &long)
	testing.expect_value(t, int(reply[19]), net.QUERY_HOSTNAME_MAX)
	testing.expect_value(t, int(reply[20 + net.QUERY_HOSTNAME_MAX]), net.QUERY_MAP_MAX)
	cut, read_back := net.query_read_reply(reply, 77)
	testing.expect(t, read_back, "the cut reply reads")
	testing.expect_value(t, utils.short_string_text(&cut.hostname), "ABCDEFGHIJKLMNOPQRSTUVW")
}

// The round in a snapshot is a delta against the base's, as the soldiers are: read back as
// it was, the ended phase's winner and countdown with it, and smaller than whole when only
// the clock moved.
@(test)
round_delta :: proc(t: ^testing.T) {
	base := game.Round{phase = game.Playing{}, time_left = 900}
	base.captures[.Alpha], base.captures[.Bravo] = 3, 2
	ticked := base
	ticked.time_left -= 1

	encode :: proc(round, base: ^game.Round, buf: []u8) -> []u8 {
		b := net.buffer_writer(buf)
		net.net_round(&b, round, base)
		return net.buffer_written(&b)
	}
	decode :: proc(data: []u8, base: ^game.Round) -> (round: game.Round, ok: bool) {
		b := net.buffer_reader(data)
		net.net_round(&b, &round, base)
		return round, net.buffer_done(&b)
	}
	whole_buf, delta_buf: [64]u8
	whole := encode(&ticked, nil, whole_buf[:])
	delta := encode(&ticked, &base, delta_buf[:])
	testing.expectf(t, len(delta) < len(whole), "a tick's clock alone is smaller as a delta (%d bytes) than whole (%d)", len(delta), len(whole))
	got, ok := decode(delta, &base)
	testing.expect(t, ok && got.time_left == 899 && got.captures == ticked.captures, "and reads back against the base")
	_, playing := got.phase.(game.Playing)
	testing.expect(t, playing, "still playing")

	ended := ticked
	ended.phase = game.Ended{winner = .Bravo, countdown = 300}
	ended.captures[.Bravo] = 10
	buf: [64]u8
	got, ok = decode(encode(&ended, &base, buf[:]), &base)
	over, is_ended := got.phase.(game.Ended)
	testing.expect(t, ok && is_ended && over.winner == .Bravo && over.countdown == 300 && got.captures[.Bravo] == 10, "the round's end, against a round being played")
	got, ok = decode(encode(&ended, nil, buf[:]), nil)
	over, is_ended = got.phase.(game.Ended)
	testing.expect(t, ok && is_ended && over.winner == .Bravo && got.time_left == 899, "and whole")
}

// A Maybe tells nil from a 0 across the wire and a copy: a flag held by soldier 0, a
// thing of nobody's taken whole from one that is somebody's.
@(test)
maybe_tags :: proc(t: ^testing.T) {
	src, dst: game.Thing
	src.holder = game.Soldier_Id(0)
	src.owner = game.Soldier_Id(3)
	net.fields_copy(net.THING_FIELDS, &dst, &src)
	testing.expect_value(t, dst.holder, game.Soldier_Id(0))
	testing.expect_value(t, dst.owner, game.Soldier_Id(3))
	net.fields_copy(net.THING_FIELDS, &src, &game.Thing{})
	testing.expect(t, src.holder == nil && src.owner == nil, "nil copied over a value")

	buf: [1024]u8
	for held in ([]Maybe(game.Thing_Id){game.Thing_Id(0), game.Thing_Id(5), nil}) {
		base, now, got: game.Soldier
		base.carrying.held = game.Thing_Id(2) if held == nil else nil
		now.carrying.held = held
		w := net.buffer_writer(buf[:])
		net.fields_serialize(&w, net.SOLDIER_SERVED_FIELDS, &now, &base)
		r := net.buffer_reader(buf[:net.buffer_bytes(&w)])
		got = base
		net.fields_serialize(&r, net.SOLDIER_SERVED_FIELDS, &got, &base)
		testing.expectf(t, got.carrying.held == held, "held %v as a delta read back %v", held, got.carrying.held)
	}
}

// Wire 49: the public lobby's redirect names the gather match server and carries a note.
@(test)
gather_redirect_wire :: proc(t: ^testing.T) {
	buf: [net.MTU]u8
	m: net.Msg_Gather_Redirect
	utils.short_string_set(&m.address, "gather.example:23074")
	utils.short_string_set(&m.note, "The gather is starting.")
	bytes := net.build(buf[:], .Gather_Redirect, net.msg_gather_redirect, &m)
	testing.expect(t, bytes != nil)
	b := net.buffer_reader(bytes)
	kind: net.Msg_Kind
	net.msg_kind(&b, &kind)
	heard: net.Msg_Gather_Redirect
	net.msg_gather_redirect(&b, &heard)
	testing.expect(t, net.buffer_done(&b))
	testing.expect_value(t, kind, net.Msg_Kind.Gather_Redirect)
	testing.expect_value(t, utils.short_string_text(&heard.address), "gather.example:23074")
	testing.expect_value(t, utils.short_string_text(&heard.note), "The gather is starting.")
	testing.expect(t, .Gather_Redirect in net.RELIABLE, "a redirect is reliable")
}

// Wire 43: the .Practice action and Msg_SSM_State roster/practice/map_name round-trip, including the
// Training Dummy challenger (slot SSM_NO_SLOT) and practice=false.
@(test)
ssm_practice_wire :: proc(t: ^testing.T) {
	testing.expect_value(t, net.VERSION, 58)
	buf: [net.MTU]u8

	action := net.Msg_SSM_Action{action = .Practice, fighter = .Dhalsim, primary_power = .Yoga_Fire, secondary_power = .Yoga_Flame}
	bytes := net.build(buf[:], .SSM_Action, net.msg_ssm_action, &action)
	testing.expect(t, bytes != nil)
	b := net.buffer_reader(bytes)
	kind: net.Msg_Kind
	heard_action: net.Msg_SSM_Action
	net.msg_kind(&b, &kind)
	net.msg_ssm_action(&b, &heard_action)
	testing.expect(t, net.buffer_done(&b))
	testing.expect_value(t, kind, net.Msg_Kind.SSM_Action)
	testing.expect_value(t, heard_action.action, net.SSM_Action_Kind.Practice)
	testing.expect_value(t, heard_action.fighter, net.SSM_Fighter.Dhalsim)
	testing.expect_value(t, heard_action.primary_power, net.SSM_Primary_Power.Yoga_Fire)
	testing.expect_value(t, heard_action.secondary_power, net.SSM_Secondary_Power.Yoga_Flame)

	state: net.Msg_SSM_State
	state.active = true
	state.phase = .Fighting
	state.practice = true
	utils.short_string_set(&state.map_name, "SMB_DreamLand")
	state.round = 1
	state.champion = net.SSM_Player{slot = 2, fighter = .Ken, name = utils.short_string(net.NAME_LEN, "Champ"), primary_power = .Shoryuken, secondary_power = .Yoga_Flame}
	state.challenger = net.SSM_Player{slot = net.SSM_NO_SLOT, fighter = .Ryu, name = utils.short_string(net.NAME_LEN, "Training Dummy"), primary_power = .Hadouken, secondary_power = .Shoryuken}
	state.roster_count = 2
	state.roster[0] = state.champion
	state.roster[1] = state.challenger
	state.roster_looks[0] = {
		gostek = .Waifu, shirt = {20, 30, 40, 255}, pants = {50, 60, 70, 255}, skin = {80, 90, 100, 255},
		hair = {110, 120, 130, 255}, jet = {140, 150, 160, 255}, hair_style = .Afro, hair_custom = 3,
		head_style = .Waifu, chain_style = .Gold_Chain, eyewear = .Sunglasses,
	}
	state.roster_looks[1] = {
		gostek = .Kang, shirt = {1, 2, 3, 255}, pants = {4, 5, 6, 255}, skin = {7, 8, 9, 255},
		hair = {10, 11, 12, 255}, jet = {13, 14, 15, 255}, hair_style = .Punk, hair_custom = 1,
		head_style = .Hat, chain_style = .Dog_Tags, eyewear = .None,
	}
	for practice in ([2]bool{true, false}) {
		state.practice = practice
		bytes = net.build(buf[:], .SSM_State, net.msg_ssm_state, &state)
		testing.expect(t, bytes != nil)
		b = net.buffer_reader(bytes)
		heard: net.Msg_SSM_State
		net.msg_kind(&b, &kind)
		net.msg_ssm_state(&b, &heard)
		testing.expect(t, net.buffer_done(&b))
		testing.expect_value(t, kind, net.Msg_Kind.SSM_State)
		testing.expect(t, heard == state, "the practice state came through the wire")
		testing.expect_value(t, heard.practice, practice)
		testing.expect_value(t, utils.short_string_text(&heard.map_name), "SMB_DreamLand")
		testing.expect_value(t, heard.challenger.slot, u8(net.SSM_NO_SLOT))
		testing.expect_value(t, utils.short_string_text(&heard.challenger.name), "Training Dummy")
		testing.expect_value(t, heard.champion.primary_power, net.SSM_Primary_Power.Shoryuken)
		testing.expect_value(t, heard.champion.secondary_power, net.SSM_Secondary_Power.Yoga_Flame)
		testing.expect_value(t, heard.roster_count, u8(2))
		testing.expect_value(t, heard.roster[0].slot, u8(2))
		testing.expect_value(t, utils.short_string_text(&heard.roster[1].name), "Training Dummy")
	}
}

// Wire 55: the gather state carries the queue's per-player acceptances, and a worst-case
// state fits one packet.
@(test)
gather_state_queue_players_wire :: proc(t: ^testing.T) {
	testing.expect_value(t, net.VERSION, 58)
	state: net.Msg_Gather_State
	state.phase = .Accept
	state.queue_count = 2
	state.queue_kind = .Open
	state.dm_joined = true
	state.accept_ready = true
	state.accept_count = 3
	state.votes_alpha[4] = 2
	state.votes_bravo[7] = 1
	utils.short_string_set(&state.queue_names[0], "Alice")
	utils.short_string_set(&state.queue_names[1], "Bob")
	state.queue_accepts[0] = true
	buf: [net.MTU]u8
	bytes := net.build(buf[:], .Gather_State, net.msg_gather_state, &state)
	testing.expect(t, bytes != nil)
	b := net.buffer_reader(bytes)
	kind: net.Msg_Kind
	heard: net.Msg_Gather_State
	net.msg_kind(&b, &kind)
	net.msg_gather_state(&b, &heard)
	testing.expect(t, net.buffer_done(&b))
	testing.expect_value(t, kind, net.Msg_Kind.Gather_State)
	testing.expect_value(t, heard.queue_count, u8(2))
	testing.expect_value(t, utils.short_string_text(&heard.queue_names[0]), "Alice")
	testing.expect_value(t, utils.short_string_text(&heard.queue_names[1]), "Bob")
	testing.expect_value(t, heard.queue_accepts[0], true)
	testing.expect_value(t, heard.queue_accepts[1], false)
	testing.expect_value(t, heard.dm_joined, true)
	testing.expect_value(t, heard.phase, net.Gather_Phase.Accept)
	testing.expect_value(t, heard.accept_ready, true)
	testing.expect_value(t, heard.accept_count, u8(3))
	testing.expect_value(t, heard.votes_alpha[4], u8(2))
	testing.expect_value(t, heard.votes_bravo[7], u8(1))

	// Wire 54: each roster entry carries whether that player is sending voice now.
	state.roster_count = 1
	state.roster[0] = {slot = 3, team = .Bravo, name = utils.short_string(net.NAME_LEN, "Alice"), mmr = 1000, captain = true, voice = true}
	bytes = net.build(buf[:], .Gather_State, net.msg_gather_state, &state)
	testing.expect(t, bytes != nil)
	b = net.buffer_reader(bytes)
	net.msg_kind(&b, &kind)
	heard = {}
	net.msg_gather_state(&b, &heard)
	testing.expect(t, net.buffer_done(&b))
	testing.expect_value(t, heard.roster_count, u8(1))
	testing.expect_value(t, heard.roster[0].voice, true)
	testing.expect_value(t, heard.roster[0].captain, true)

	long := "01234567890123456789012345678901"
	state.queue_count = net.GATHER_ROSTER_MAX
	state.roster_count = net.GATHER_ROSTER_MAX
	for i in 0 ..< net.GATHER_ROSTER_MAX {
		utils.short_string_set(&state.queue_names[i], long)
		state.roster[i] = {slot = u8(i), team = .Alpha, name = utils.short_string(net.NAME_LEN, long), mmr = 1000, captain = i == 0}
	}
	for &name in state.map_names do utils.short_string_set(&name, long)
	utils.short_string_set(&state.dm_map, long)
	utils.short_string_set(&state.queue_host, long)
	utils.short_string_set(&state.queue_clan, long)
	bytes = net.build(buf[:], .Gather_State, net.msg_gather_state, &state)
	testing.expectf(t, bytes != nil && len(bytes) <= net.MTU, "the maximum gather state fits the MTU (%d bytes)", len(bytes))
}

// Wire 54: the gather summary carries each player's soldat-stats-web rating and the
// counted rounds its averages divide by.
@(test)
gather_summary_rating_wire :: proc(t: ^testing.T) {
	testing.expect_value(t, net.VERSION, 58)
	m: net.Msg_Gather_Summary
	m.count = 1
	m.mvp_slot = 2
	m.players[0] = {
		slot = 2,
		team = .Alpha,
		name = utils.short_string(net.NAME_LEN, "Alice"),
		mmr = 1125,
		kills = 14,
		deaths = 6,
		rating = 84,
		rounds = 3,
	}
	buf: [net.MTU]u8
	bytes := net.build(buf[:], .Gather_Summary, net.msg_gather_summary, &m)
	testing.expect(t, bytes != nil)
	b := net.buffer_reader(bytes)
	kind: net.Msg_Kind
	heard: net.Msg_Gather_Summary
	net.msg_kind(&b, &kind)
	net.msg_gather_summary(&b, &heard)
	testing.expect(t, net.buffer_done(&b))
	testing.expect_value(t, kind, net.Msg_Kind.Gather_Summary)
	testing.expect_value(t, heard.count, u8(1))
	testing.expect_value(t, heard.players[0].rating, u16(84))
	testing.expect_value(t, heard.players[0].rounds, u8(3))
	testing.expect_value(t, heard.players[0].kills, u32(14))
	testing.expect_value(t, heard.mvp_slot, u8(2))
}

// A worst-case SSM state (full queue and roster, long names, six gostek looks) fits one packet.
@(test)
ssm_state_fits_mtu :: proc(t: ^testing.T) {
	state: net.Msg_SSM_State
	state.active = true
	state.phase = .Fighting
	utils.short_string_set(&state.map_name, "SMB_DreamLand")
	state.round = 1
	state.queue_count = net.SSM_QUEUE_MAX
	state.roster_count = net.SSM_MAX_FIGHTERS
	long_name := "01234567890123456789012345678901"
	for i in 0 ..< net.SSM_QUEUE_MAX {
		state.queue[i] = {slot = u8(i), fighter = .Ken, name = utils.short_string(net.NAME_LEN, long_name), primary_power = .Shoryuken, secondary_power = .Yoga_Flame}
	}
	for i in 0 ..< net.SSM_MAX_FIGHTERS {
		state.roster[i] = {slot = u8(i), fighter = .Ryu, name = utils.short_string(net.NAME_LEN, long_name), primary_power = .Hadouken, secondary_power = .Shoryuken}
		state.roster_looks[i] = {
			gostek = .Furry, shirt = {255, 255, 255, 255}, pants = {255, 255, 255, 255}, skin = {255, 255, 255, 255},
			hair = {255, 255, 255, 255}, jet = {255, 255, 255, 255}, hair_style = .Dreadlocks, hair_custom = 255,
			head_style = .Backwards_Cap, chain_style = .Gold_Chain, eyewear = .Sunglasses,
		}
	}
	state.champion = state.roster[0]
	state.challenger = state.roster[1]
	state.winner_slot = 0
	utils.short_string_set(&state.winner_name, long_name)
	utils.short_string_set(&state.loser_name, long_name)
	buf: [net.MTU]u8
	bytes := net.build(buf[:], .SSM_State, net.msg_ssm_state, &state)
	testing.expectf(t, bytes != nil, "the maximum SSM state is built")
	if bytes != nil {
		testing.expectf(t, len(bytes) <= net.MTU, "the maximum SSM state fits the MTU (%d bytes)", len(bytes))
	}
}

// Wire 43: Msg_SSM_Input aim vector, extra bits, and the six-fighter combat frame round-trip.
// per-fighter frame.jetting flag round-trip.
@(test)
ssm_jet_wire :: proc(t: ^testing.T) {
	testing.expect_value(t, net.VERSION, 58)
	testing.expect_value(t, net.SSM_INPUT_JET, u8(1 << 0))
	testing.expect_value(t, net.SSM_INPUT_PRONE, u8(1 << 1))
	buf: [net.MTU]u8

	input := net.Msg_SSM_Input{
		dir     = net.SSM_INPUT_RIGHT | net.SSM_INPUT_AIM_LEFT,
		buttons = net.SSM_INPUT_LIGHT,
		extra   = net.SSM_INPUT_JET | net.SSM_INPUT_PRONE,
		aim_x   = 0.75,
		aim_y   = -0.25,
	}
	bytes := net.build(buf[:], .SSM_Input, net.msg_ssm_input, &input)
	testing.expect(t, bytes != nil)
	b := net.buffer_reader(bytes)
	kind: net.Msg_Kind
	heard_input: net.Msg_SSM_Input
	net.msg_kind(&b, &kind)
	net.msg_ssm_input(&b, &heard_input)
	testing.expect(t, net.buffer_done(&b))
	testing.expect_value(t, kind, net.Msg_Kind.SSM_Input)
	testing.expect(t, heard_input == input, "the input and aim came through the wire")
	testing.expect_value(t, heard_input.extra, net.SSM_INPUT_JET | net.SSM_INPUT_PRONE)
	testing.expect_value(t, heard_input.aim_x, f32(0.75))
	testing.expect_value(t, heard_input.aim_y, f32(-0.25))

	frame: net.Msg_SSM_Frame
	frame.phase = .Fighting
	frame.round = 1
	frame.timer_ticks = u16(3600)
	frame.fighters[0].active = true
	frame.fighters[0].slot = 0
	frame.fighters[0].lives = 2
	frame.fighters[0].points = -1
	frame.fighters[0].shield = true
	frame.fighters[0].character = .Ryu
	frame.fighters[0].state = .Cannon
	frame.fighters[0].jetting = true
	frame.fighters[0].health = 100
	frame.fighters[0].x = 900.5
	frame.fighters[0].y = 42.25
	frame.fighters[0].fuel = 77
	frame.fighters[0].legs = 5
	frame.fighters[0].legs_frame = 12
	frame.fighters[0].body = 21
	frame.fighters[0].body_frame = 4
	frame.fighters[1].active = true
	frame.fighters[1].slot = 1
	frame.fighters[1].points = 5
	frame.fighters[1].character = .Ken
	frame.fighters[1].state = .Prone
	frame.fighters[1].jetting = true
	frame.fighters[1].health = 100
	frame.fighters[1].x = 1400.0
	frame.fighters[1].y = 20.0
	frame.fighters[1].fuel = 33
	frame.fighters[1].legs = 33
	frame.fighters[1].legs_frame = 26
	frame.fighters[1].body = 33
	frame.fighters[1].body_frame = 26
	frame.fighters[0].weapon = .USSOCOM
	frame.fighters[0].ammo = 5
	frame.fighters[0].parachute = true
	frame.fighters[0].death_health = -120
	frame.fighters[0].death_part = 12
	frame.fighters[0].death_vx = 3.5
	frame.fighters[0].death_vy = -7.25
	frame.fighters[1].weapon = .Chainsaw
	frame.fighters[0].kits = net.SSM_KIT_BERSERK | net.SSM_KIT_PREDATOR
	frame.fighters[0].aim_x = 0.5
	frame.fighters[0].aim_y = -0.5
	frame.drops[0] = {active = true, weapon = .Knife, x = 101.5, y = 77.25, flip = true, angle = 0.75}
	frame.drops[1] = {active = true, weapon = .Lightsaber, x = 111.5, y = 87.25, flip = false, angle = -1.25}
	frame.kits[0] = {active = true, kind = .Vest, x = 55.5, y = 33.25}
	frame.bullets[0] = {active = true, owner = 1, weapon = .Shuriken, x = 12.5, y = 34.5, vx = 4.25, vy = -1.5, timeout = 9, stuck = true}
	frame.sfx_serial = 42
	frame.sfx_count = 5
	frame.sfx[0] = {kind = .Fire, weapon = .USSOCOM, owner = 3, x = 3.5, y = -9.25}
	frame.sfx[1] = {kind = .Triple_Kill, weapon = .Lightsaber, owner = 2, x = -1.5, y = 8.25}
	frame.sfx[2] = {kind = .Deflect, weapon = .Shuriken, owner = 1, x = 2.5, y = -3.5}
	frame.sfx[3] = {kind = .Kill, weapon = .Lightsaber, owner = 2, victim = 4, x = -4.5, y = 1.25}
	frame.sfx[4] = {kind = .Blood, weapon = .Barrett, owner = 1, victim = 3, x = 4.5, y = -2.25}
	bytes = net.build(buf[:], .SSM_Frame, net.msg_ssm_frame, &frame)
	testing.expect(t, bytes != nil)
	b = net.buffer_reader(bytes)
	heard_frame: net.Msg_SSM_Frame
	net.msg_kind(&b, &kind)
	net.msg_ssm_frame(&b, &heard_frame)
	testing.expect(t, net.buffer_done(&b))
	testing.expect_value(t, kind, net.Msg_Kind.SSM_Frame)
	testing.expect(t, heard_frame == frame, "the Prone/jetting frame came through the wire")
	testing.expect_value(t, heard_frame.fighters[0].state, net.SSM_Fighter_State.Cannon)
	testing.expect_value(t, heard_frame.fighters[0].jetting, true)
	testing.expect_value(t, heard_frame.fighters[1].state, net.SSM_Fighter_State.Prone)
	testing.expect_value(t, heard_frame.fighters[1].jetting, true)
	testing.expect_value(t, heard_frame.fighters[0].fuel, u8(77))
	testing.expect_value(t, heard_frame.fighters[0].legs, u8(5))
	testing.expect_value(t, heard_frame.fighters[1].body_frame, u8(26))
	testing.expect_value(t, heard_frame.fighters[0].weapon, res.Weapon.USSOCOM)
	testing.expect_value(t, heard_frame.fighters[0].ammo, u16(5))
	testing.expect_value(t, heard_frame.fighters[0].parachute, true)
	testing.expect_value(t, heard_frame.fighters[0].death_health, i32(-120))
	testing.expect_value(t, heard_frame.fighters[0].death_part, u8(12))
	testing.expect_value(t, heard_frame.fighters[0].death_vx, f32(3.5))
	testing.expect_value(t, heard_frame.fighters[0].death_vy, f32(-7.25))
	testing.expect_value(t, heard_frame.fighters[1].weapon, res.Weapon.Chainsaw)
	testing.expect_value(t, heard_frame.fighters[0].kits, net.SSM_KIT_BERSERK | net.SSM_KIT_PREDATOR)
	testing.expect_value(t, heard_frame.fighters[0].aim_x, f32(0.5))
	testing.expect_value(t, heard_frame.fighters[0].lives, u8(2))
	testing.expect_value(t, heard_frame.fighters[0].shield, true)
	testing.expect_value(t, heard_frame.drops[0].weapon, res.Weapon.Knife)
	testing.expect_value(t, heard_frame.drops[1].weapon, res.Weapon.Lightsaber)
	testing.expect_value(t, heard_frame.kits[0].kind, game.Fight_Kit_Kind.Vest)
	testing.expect_value(t, heard_frame.bullets[0].weapon, res.Weapon.Shuriken)
	testing.expect_value(t, heard_frame.bullets[0].stuck, true)
	testing.expect_value(t, heard_frame.sfx_serial, u32(42))
	testing.expect_value(t, heard_frame.sfx_count, u8(5))
	testing.expect_value(t, heard_frame.sfx[0].kind, net.SSM_Sfx_Kind.Fire)
	testing.expect_value(t, heard_frame.sfx[0].weapon, res.Weapon.USSOCOM)
	testing.expect_value(t, heard_frame.sfx[0].owner, u8(3))
	testing.expect_value(t, heard_frame.sfx[0].y, f32(-9.25))
	testing.expect_value(t, heard_frame.sfx[1].kind, net.SSM_Sfx_Kind.Triple_Kill)
	testing.expect_value(t, heard_frame.sfx[1].weapon, res.Weapon.Lightsaber)
	testing.expect_value(t, heard_frame.sfx[1].owner, u8(2))
	testing.expect_value(t, heard_frame.sfx[2].kind, net.SSM_Sfx_Kind.Deflect)
	testing.expect_value(t, heard_frame.sfx[2].weapon, res.Weapon.Shuriken)
	testing.expect_value(t, heard_frame.sfx[3].kind, net.SSM_Sfx_Kind.Kill)
	testing.expect_value(t, heard_frame.sfx[3].owner, u8(2))
	testing.expect_value(t, heard_frame.sfx[3].victim, u8(4))
	testing.expect_value(t, heard_frame.sfx[3].x, f32(-4.5))
	// Prone is appended right after Cannon in the state enum.
	testing.expect_value(t, u8(net.SSM_Fighter_State.Prone), u8(net.SSM_Fighter_State.Cannon) + 1)
}

@(test)
voice_status_wire :: proc(t: ^testing.T) {
	testing.expect(t, .Voice_Status in net.RELIABLE, "voice status is reliable")
	buf: [net.MTU]u8
	status := net.Msg_Voice_Status{slot = 4, present = true, mic_muted = true}
	bytes := net.build(buf[:], .Voice_Status, net.msg_voice_status, &status)
	testing.expect(t, bytes != nil)
	b := net.buffer_reader(bytes)
	kind: net.Msg_Kind
	heard: net.Msg_Voice_Status
	net.msg_kind(&b, &kind)
	net.msg_voice_status(&b, &heard)
	testing.expect(t, net.buffer_done(&b))
	testing.expect_value(t, kind, net.Msg_Kind.Voice_Status)
	testing.expect_value(t, heard.slot, u8(4))
	testing.expect(t, heard.present && heard.mic_muted && !heard.deafened, "mic-only mute round-trips")

	mach_bytes := net.protocol_build_message(.Mach, true, buf[:], .Voice_Status, net.msg_voice_status, &status)
	inner := net.mach_unwrap_extension(mach_bytes)
	testing.expect(t, inner != nil, "the Mach client gets voice status as an extension")
	if inner != nil {
		b = net.buffer_reader(inner)
		net.msg_kind(&b, &kind)
		net.msg_voice_status(&b, &heard)
		testing.expect(t, net.buffer_done(&b) && kind == .Voice_Status, "the Mach extension carries a current voice status")
	}
	legacy := net.protocol_build_message(.Mach, false, buf[:], .Voice_Status, net.msg_voice_status, &status)
	testing.expect(t, legacy == nil, "the old Mach client gets no unsupported status message")

	status = {slot = 4, present = false}
	bytes = net.build(buf[:], .Voice_Status, net.msg_voice_status, &status)
	b = net.buffer_reader(bytes)
	net.msg_kind(&b, &kind)
	net.msg_voice_status(&b, &heard)
	testing.expect(t, net.buffer_done(&b))
	testing.expect(t, !heard.present && !heard.mic_muted && !heard.deafened, "a cleared slot round-trips")
}
