package server

import "core:os"
import "core:testing"
import "core:time"

import "../../core/game"
import net "../../core/network"
import res "../../core/resources"

// v0.39.0 server batch: gather damage cap, rope, 45-second player pause limit, and the
// 10-second map-start countdown. SSF3 mouse-aim facing has its own test in ssf3_test.odin.

GATHER_V039_PORT_HOLD :: 40054
GATHER_V039_PORT_PAUSE :: 40055

// ── Damage cap + rope ─────────────────────────────────────────────────────────────

@(private = "file")
v039_spawn :: proc(g: ^game.Game, slot: int, team: res.Team) {
	game.apply_ruling(&g.world, &g.resources, game.Respawn{
		target    = game.Soldier_Id(slot),
		life      = 1,
		team      = team,
		primary   = .AK74,
		secondary = .Knife,
		pos       = game.spawn_point(g.world.polymap, team, &g.world.rng),
	})
}

@(private = "file")
v039_judge_hit :: proc(g: ^game.Game, shooter, target: game.Soldier_Id, weapon: res.Weapon, amount: f32, part: u8 = 1) {
	game.emit(&g.output, game.Hit{
		shooter = shooter,
		target  = target,
		weapon  = weapon,
		amount  = amount,
		part    = part,
		pos     = g.world.soldiers[target].body.pos,
	})
	game.judge(&g.world, &g.resources, g.authority, &g.output)
}

// Gather tuning sets rope and the 50-damage cap; `Rules` carries both, and capped damage
// makes health, Damage rulings and the gather stats agree. Ordinary weapons below the cap
// are unchanged, a public/default game stays uncapped, and kill commands stay lethal.
@(test)
gather_v039_damage_cap_and_rope :: proc(t: ^testing.T) {
	gather_test_enter_assets()

	// Tuning: rope allowed, 50 max per hit on gather servers.
	settings := game.DEFAULT_GAME_SETTINGS
	gather_tune_settings(&settings)
	settings.weapons = res.GATHER_WEAPONS
	testing.expect_value(t, settings.rope, true)
	testing.expect_value(t, settings.max_hit_damage, f32(50.0))

	g := new(game.Game)
	defer free(g)
	testing.expect(t, game.game_init(g, settings, authority = true))
	defer game.game_destroy(g)
	testing.expect(t, game.game_start_round(g, "ctf_Ash", seed = 7))
	// The round's rules carry the gather rope and damage cap.
	testing.expect_value(t, g.world.rules.rope, true)
	testing.expect_value(t, g.world.rules.max_hit_damage, f32(50.0))
	testing.expect_value(t, g.settings.max_hit_damage, f32(50.0))

	v039_spawn(g, 0, .Alpha)
	v039_spawn(g, 1, .Bravo)
	// A 100 HP gather player (the game's default is 150; the cap is independent of it).
	g.world.soldiers[1].vitals.health = 100.0
	g.world.soldiers[1].vitals.dead = false

	// hit_damage: M79/LAW direct and a blast hit cap at 50; a normal hit below stays 20;
	// kill asks stay lethal; friendly fire still does nothing.
	testing.expect(t, game.hit_damage(&g.world, game.Hit{shooter = 0, target = 1, weapon = .AK74, amount = 20}) == 20)
	testing.expect(t, game.hit_damage(&g.world, game.Hit{shooter = 0, target = 1, weapon = .M79, amount = 200}) == 50)
	testing.expect(t, game.hit_damage(&g.world, game.Hit{shooter = 0, target = 1, weapon = .LAW, amount = 200}) == 50)
	testing.expect(t, game.hit_damage(&g.world, game.Hit{shooter = 0, target = 1, weapon = .M79, amount = 200, part = 0}) == 50)
	testing.expect(t, game.hit_damage(&g.world, game.Hit{shooter = 0, target = 1, weapon = .Punch, amount = game.KILL_WOUND, uncapped = true}) == game.KILL_WOUND)
	g.world.soldiers[0].team = .Bravo
	testing.expect(t, game.hit_damage(&g.world, game.Hit{shooter = 0, target = 1, weapon = .M79, amount = 200}) == 0)
	g.world.soldiers[0].team = .Alpha

	// Attach a minimal gather Playing state so gather_observe_tick records the stats.
	sv := new(Server)
	defer free(sv)
	sv.gather.enabled = true
	sv.gather.active = true
	sv.gather.phase = .Playing
	sv.game = g
	for i in 0 ..< 2 {
		sv.players[i].joined = true
		sv.players[i].gather_in_match = true
	}
	sv.players[0].team = .Alpha
	sv.players[1].team = .Bravo

	// Normal weapon below the cap: AK74 20 leaves 80 and records 20 dealt/taken.
	v039_judge_hit(g, 0, 1, .AK74, 20)
	testing.expect_value(t, g.world.soldiers[1].vitals.health, f32(80.0))

	// M79 direct: a 200 hit takes 50, not the whole 100 HP; target survives at 50.
	g.world.soldiers[1].vitals.health = 100.0
	v039_judge_hit(g, 0, 1, .M79, 200, part = 1)
	testing.expect_value(t, g.world.soldiers[1].vitals.health, f32(50.0))
	testing.expect(t, !g.world.soldiers[1].vitals.dead, "one M79 direct hit is not a one-shot")

	// LAW direct: likewise 50.
	g.world.soldiers[1].vitals.health = 100.0
	v039_judge_hit(g, 0, 1, .LAW, 200, part = 1)
	testing.expect_value(t, g.world.soldiers[1].vitals.health, f32(50.0))
	testing.expect(t, !g.world.soldiers[1].vitals.dead, "one LAW direct hit is not a one-shot")

	// Explosion hit (the engine emits weapon .M79 for rocket blasts): likewise 50.
	g.world.soldiers[1].vitals.health = 100.0
	v039_judge_hit(g, 0, 1, .M79, 200, part = 0)
	testing.expect_value(t, g.world.soldiers[1].vitals.health, f32(50.0))
	testing.expect(t, !g.world.soldiers[1].vitals.dead, "one explosion hit is not a one-shot")

	// The Damage rulings and gather stats recorded the capped numbers: 20 + 50 + 50 + 50.
	gather_observe_tick(sv)
	testing.expect_value(t, sv.gather.stats[0].damage_dealt, f64(170.0))
	testing.expect_value(t, sv.gather.stats[1].damage_taken, f64(170.0))
	testing.expect_value(t, sv.gather.stats[0].shots_hit, i64(4))
	testing.expect_value(t, sv.gather.stats[1].deaths, i64(0))
	testing.expect_value(t, g.world.soldiers[1].vitals.health, f32(50.0))

	// Kill commands stay lethal under the cap (uncapped kill asks).
	g.world.soldiers[1].vitals.health = 100.0
	game.world_ask_kill(&g.world, 1, false)
	game.judge(&g.world, &g.resources, g.authority, &g.output)
	testing.expect(t, g.world.soldiers[1].vitals.dead, "/kill still kills a full-health player in a gather")

	// A normal (non-gather) game is unchanged: max_hit_damage 0, so an M79 hit is 200.
	public_settings := game.DEFAULT_GAME_SETTINGS
	public_settings.weapons = res.GATHER_WEAPONS
	testing.expect_value(t, public_settings.max_hit_damage, f32(0.0))
	pg := new(game.Game)
	defer free(pg)
	testing.expect(t, game.game_init(pg, public_settings, authority = true))
	defer game.game_destroy(pg)
	testing.expect(t, game.game_start_round(pg, "ctf_Ash", seed = 7))
	testing.expect_value(t, pg.world.rules.max_hit_damage, f32(0.0))
	v039_spawn(pg, 0, .Alpha)
	v039_spawn(pg, 1, .Bravo)
	pg.world.soldiers[1].vitals.health = 100.0
	testing.expect(t, game.hit_damage(&pg.world, game.Hit{shooter = 0, target = 1, weapon = .M79, amount = 200}) == 200)
	v039_judge_hit(pg, 0, 1, .M79, 200, part = 1)
	testing.expect(t, pg.world.soldiers[1].vitals.dead, "a public/non-gather M79 hit still one-shots 100 HP")
}

// ── 45-second player pause limit ──────────────────────────────────────────────────

// A player's !p pause auto-unpauses exactly at 45*TICK_RATE ticks: broadcast Pause false
// with PAUSE_NO_PLAYER plus a system chat line; a manual !up clears the timer; an admin
// pause has no timer and is unchanged; the waiting-room DM pause still has no timer.
@(test)
gather_v039_pause_limit :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_v039_pause_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	names := [2]string{"L0", "L1"}
	tokens := [2]string{"l0t", "l1t"}
	for i in 0 ..< 2 {
		testing.expectf(t, gtest_seed_account(&db, names[i], tokens[i], 1000, now) != 0, "seed %s", names[i])
	}
	gather_db_close(&db)

	config: res.Server_Config
	sv := gtest_start_gather(t, &config, GATHER_V039_PORT_PAUSE, db_path)
	defer free(sv)
	defer server_destroy(sv)

	clients: [2]^GTest_Client
	for i in 0 ..< 2 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], GATHER_V039_PORT_PAUSE), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([dynamic]^GTest_Client)
	defer delete(live)
	for c in clients do append(&live, c)
	testing.expect(t, gtest_clients_ready(sv, live[:], true), "both connected")
	p0, p1 := clients[0], clients[1]

	// Two players in the waiting-room deathmatch: it plays (no pause timer for the DM).
	gtest_action(p0, .Join_Deathmatch, 0)
	gtest_action(p1, .Join_Deathmatch, 0)
	for _ in 0 ..< 60 {
		gtest_pump(sv, live[:], 1)
		if !server_paused(sv) do break
	}
	testing.expect(t, !server_paused(sv), "the deathmatch plays")
	testing.expect_value(t, sv.pause_deadline, u32(0))

	// P0's !p starts a 45-second timer.
	gtest_say(p0, "!p")
	gtest_pump(sv, live[:], 8)
	testing.expect(t, server_paused(sv), "!p pauses")
	owner, has_owner := sv.pause_owner.?
	testing.expect(t, has_owner && owner == p0.slot, "P0 owns the pause")
	testing.expect(t, sv.pause_deadline > 0, "the player pause has a deadline")
	remaining := i64(sv.pause_deadline) - i64(sv.ticks)
	testing.expect(t, remaining > i64(PAUSE_PLAYER_LIMIT_TICKS) - 20 && remaining <= i64(PAUSE_PLAYER_LIMIT_TICKS), "the timer is 45 seconds")
	testing.expect(t, gtest_chat_text_has(p0, "45 seconds"), "the pause message mentions the 45 second limit")

	// One tick before the deadline it is still paused; at the deadline it auto-unpauses.
	sv.ticks = sv.pause_deadline - 2
	gtest_pump(sv, live[:], 1)
	testing.expect(t, server_paused(sv), "still paused one tick before 45 seconds")
	testing.expect_value(t, sv.pause_owner.?, p0.slot)
	gtest_pump(sv, live[:], 2)
	testing.expect(t, !server_paused(sv), "the player pause auto-unpauses at 45 seconds")
	testing.expect(t, sv.pause_owner == nil, "the auto-unpause clears the owner")
	testing.expect_value(t, sv.pause_deadline, u32(0))
	for c in live {
		testing.expectf(t, !c.pause.paused && c.pause.by_slot == net.PAUSE_NO_PLAYER && c.pause.by_name.length == 0, "%s received the auto-unpause", c.name)
	}
	testing.expect(t, gtest_chat_text_has(p0, "auto-unpaused") && gtest_chat_text_has(p0, "45 second"), "the system chat announces the auto-unpause")
	clock_before := sv.game.round.time_left
	gtest_pump(sv, live[:], 10)
	testing.expect(t, sv.game.round.time_left < clock_before, "the clock runs again after the auto-unpause")

	// A manual !up clears the timer.
	gtest_say(p1, "!p")
	gtest_pump(sv, live[:], 8)
	testing.expect(t, server_paused(sv), "P1 may pause")
	testing.expect(t, sv.pause_deadline > 0, "P1's pause has a deadline too")
	gtest_say(p1, "!up")
	gtest_pump(sv, live[:], 8)
	testing.expect(t, !server_paused(sv), "P1's !up unpauses")
	testing.expect_value(t, sv.pause_deadline, u32(0))

	// An admin pause has no 45-second timer: it stays paused past the old deadline.
	sv.players[p1.slot].admin = true
	gtest_say(p1, "/pause")
	gtest_pump(sv, live[:], 10)
	testing.expect(t, server_paused(sv), "the admin pause pauses")
	testing.expect(t, sv.pause_owner == nil, "no player owns the admin pause")
	testing.expect_value(t, sv.pause_deadline, u32(0))
	sv.ticks += u32(PAUSE_PLAYER_LIMIT_TICKS) + 100
	gtest_pump(sv, live[:], 5)
	testing.expect(t, server_paused(sv), "the admin pause is unaffected by the 45 second limit")
	gtest_say(p1, "/unpause")
	gtest_pump(sv, live[:], 10)
	testing.expect(t, !server_paused(sv), "the admin unpauses")
	testing.expect_value(t, sv.pause_deadline, u32(0))

	// A round reset clears a leftover player pause timer.
	sv.pause_owner = p0.slot
	sv.pause_deadline = sv.ticks + 50
	pause_round_reset(sv)
	testing.expect(t, sv.pause_owner == nil && sv.pause_deadline == 0, "a round reset clears the pause timer")
}

// ── 10-second map-start countdown ────────────────────────────────────────────────

// A gather map starts held for 10 seconds: round paused, Msg_Pause{by_slot=PAUSE_MAP_START},
// state.vote_seconds counts down 10..1, !p/!up are refused, a joiner receives the hold pause,
// the 45s player timer never owns it, it ends with Pause false/PAUSE_MAP_START, and an admin
// unpause ends a later hold early. Rope is on in the gather's Map message.
@(test)
gather_v039_map_start_hold :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_v039_hold_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	names := [7]string{"H0", "H1", "H2", "H3", "H4", "H5", "Spec"}
	tokens := [7]string{"h0t", "h1t", "h2t", "h3t", "h4t", "h5t", "h6t"}
	for i in 0 ..< 7 {
		testing.expectf(t, gtest_seed_account(&db, names[i], tokens[i], 1000, now) != 0, "seed %s", names[i])
	}
	gather_db_close(&db)

	config: res.Server_Config
	sv := gtest_start_gather(t, &config, GATHER_V039_PORT_HOLD, db_path)
	defer free(sv)
	defer server_destroy(sv)
	// Gather tuning reaches the server: rope on, damage capped at 50.
	testing.expect_value(t, sv.game.settings.rope, true)
	testing.expect_value(t, sv.game.settings.max_hit_damage, f32(50.0))

	clients: [6]^GTest_Client
	for i in 0 ..< 6 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], GATHER_V039_PORT_HOLD), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([dynamic]^GTest_Client)
	defer delete(live)
	for c in clients do append(&live, c)
	testing.expect(t, gtest_clients_ready(sv, live[:], true), "six connected")
	m0, m1 := clients[0], clients[1]

	// Six queue; Alpha votes map 0; the map starts held for 10 seconds.
	for c in live do gtest_action(c, .Join_Queue, 0)
	for _ in 0 ..< 120 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.active && sv.gather.phase == .Vote do break
	}
	testing.expect(t, sv.gather.active && sv.gather.phase == .Vote, "the gather forms")
	for s in sv.gather.roster[:3] do gtest_action(gtest_find_client(live[:], s), .Vote, 0)
	gtest_pump(sv, live[:], 8)
	sv.gather.vote_deadline = sv.ticks
	for _ in 0 ..< 60 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.phase == .Playing && sv.gather.map_start_hold do break
	}
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Playing)
	testing.expect(t, sv.gather.map_start_hold, "the gather map starts held")
	testing.expect(t, server_paused(sv), "the hold pauses the round")
	if _, paused := sv.game.round.phase.(game.Paused); !paused do testing.expect(t, false, "the round is Paused during the hold")
	testing.expect(t, sv.pause_owner == nil && !sv.pause_dm, "the hold is not a player or DM pause")
	testing.expect_value(t, sv.pause_deadline, u32(0))
	testing.expect_value(t, int(i64(sv.gather.map_start_deadline) - i64(sv.ticks)), 10 * game.TICK_RATE)
	gtest_pump(sv, live[:], 1)

	// Everyone hears the PAUSE_MAP_START pause, sees the map as CTF with rope, and gets a
	// 10-second state countdown in vote_seconds.
	for c in live {
		testing.expectf(t, c.has_pause && c.pause.paused && c.pause.by_slot == net.PAUSE_MAP_START, "%s got the map-start pause", c.name)
		testing.expect_value(t, c.pause.by_name.length, u8(0))
		testing.expectf(t, c.map_mode == .CTF, "%s got the CTF map", c.name)
		testing.expectf(t, c.map_rope, "%s sees rope enabled on the gather map", c.name)
		testing.expectf(t, c.state.phase == .Playing && c.state.vote_seconds == u16(10), "%s sees MAP STARTS IN 10", c.name)
	}

	// !p cannot pause during the hold (and doesn't spend the player's pause); !up cannot end it.
	pauses_before := m0.pauses
	gtest_say(m0, "!p")
	gtest_pump(sv, live[:], 6)
	testing.expect(t, sv.gather.map_start_hold && server_paused(sv), "!p is refused during the map-start hold")
	testing.expect(t, sv.pause_owner == nil, "the refused !p doesn't take ownership")
	testing.expect(t, gtest_chat_text_has(m0, "map start countdown"), "the !p refusal says why")
	testing.expect_value(t, m0.pauses, pauses_before)
	testing.expect(t, !sv.pause_used[m0.slot], "the refused !p doesn't spend the once-per-map pause")
	gtest_say(m1, "!up")
	gtest_pump(sv, live[:], 6)
	testing.expect(t, sv.gather.map_start_hold && server_paused(sv), "!up is refused during the map-start hold")
	testing.expect(t, gtest_chat_text_has(m1, "map start countdown"), "the !up refusal says why")

	// A player joining during the hold is sent PAUSE_MAP_START and the countdown state.
	spec := new(GTest_Client)
	defer free(spec)
	testing.expect(t, gtest_open(spec, names[6], tokens[6], GATHER_V039_PORT_HOLD), "connect the spectator during the hold")
	defer if spec.link.host != nil do net.net_close(&spec.link)
	append(&live, spec)
	for _ in 0 ..< 120 {
		gtest_pump(sv, live[:], 1)
		if spec.welcomed && spec.has_pause && spec.has_state do break
	}
	testing.expect(t, spec.welcomed, "the spectator joined during the hold")
	testing.expect(t, spec.has_pause && spec.pause.paused && spec.pause.by_slot == net.PAUSE_MAP_START, "the joiner gets PAUSE_MAP_START")
	testing.expect_value(t, spec.pause.by_name.length, u8(0))
	testing.expect(t, spec.has_state && spec.state.phase == .Playing && spec.state.vote_seconds > 0 && spec.state.vote_seconds <= 10, "the joiner gets the countdown in vote_seconds")

	// The 45-second player timer never owns the hold; the countdown ticks down by the second.
	testing.expect_value(t, sv.pause_deadline, u32(0))
	sec_before := live[0].state.vote_seconds
	gtest_pump(sv, live[:], 65)
	testing.expect(t, sv.gather.map_start_hold && server_paused(sv), "the hold outlives a second of the 45s timer")
	testing.expect(t, live[0].state.vote_seconds < sec_before && live[0].state.vote_seconds > 0, "vote_seconds counts down during the hold")
	testing.expect(t, sv.pause_owner == nil && sv.pause_deadline == 0, "no player pause owns the hold")

	// Run the 10 seconds out: the hold clears, Pause false/PAUSE_MAP_START is broadcast, the
	// state countdown is 0 and the map clock starts running.
	sv.ticks = sv.gather.map_start_deadline - 1
	gtest_pump(sv, live[:], 4)
	testing.expect(t, !sv.gather.map_start_hold, "the map-start hold ends")
	testing.expect(t, !server_paused(sv), "the round resumes after the hold")
	testing.expect(t, sv.pause_owner == nil && !sv.pause_dm && sv.pause_deadline == 0, "the hold leaves no pause state")
	for c in live {
		testing.expectf(t, !c.pause.paused && c.pause.by_slot == net.PAUSE_MAP_START, "%s got Pause false/PAUSE_MAP_START", c.name)
		testing.expectf(t, c.state.vote_seconds == 0, "%s sees the countdown at 0", c.name)
	}
	clock_before := sv.game.round.time_left
	gtest_pump(sv, live[:], 10)
	testing.expect(t, sv.game.round.time_left < clock_before, "the map clock runs after the hold")

	// The hold is cleared at map end. Map 2 starts another hold; an admin unpause ends it
	// early and broadcasts the normal PAUSE_NO_PLAYER resume.
	sv.game.round.captures[.Alpha] = 10
	for _ in 0 ..< 30 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.phase == .Vote do break
	}
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Vote)
	testing.expect(t, !sv.gather.map_start_hold, "the hold is cleared when the map ends")
	for s in sv.gather.roster[3:] do gtest_action(gtest_find_client(live[:], s), .Vote, 1)
	gtest_pump(sv, live[:], 8)
	sv.gather.vote_deadline = sv.ticks
	for _ in 0 ..< 60 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.phase == .Playing && sv.gather.map_start_hold do break
	}
	testing.expect(t, sv.gather.map_start_hold && server_paused(sv), "map 2 starts held too")
	testing.expect(t, server_pause(sv, false), "an admin unpause ends the hold early")
	testing.expect(t, !sv.gather.map_start_hold, "the admin unpause clears the hold")
	testing.expect(t, !server_paused(sv), "the admin unpause resumes the round")
	testing.expect_value(t, sv.pause_deadline, u32(0))
	gtest_pump(sv, live[:], 6)
	testing.expect(t, !m0.pause.paused && m0.pause.by_slot == net.PAUSE_NO_PLAYER, "the early resume is broadcast as PAUSE_NO_PLAYER")
	testing.expect_value(t, m0.state.vote_seconds, u16(0))
}
