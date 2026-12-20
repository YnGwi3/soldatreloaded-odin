package client_test

import "core:strings"
import "core:testing"

import sim "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"
import match "../../apps/client/match"

// Offline Soldat Fight Game training runs on one of the six real fight maps picked at
// random, with core movement, the starting floor weapons and falling parachuted fighters,
// and no powers or projectiles.
@(test)
ssf3_offline_random_fight_map_movement :: proc(t: ^testing.T) {
	g := new(sim.Game)
	defer {
		sim.game_destroy(g)
		free(g)
	}
	testing.expect(t, sim.game_init(g, sim.DEFAULT_GAME_SETTINGS, authority = false))

	o := new(match.Ssf3_Offline)
	testing.expect(t, match.ssf3_offline_start(o, &g.resources, "P1", .Ryu, 0))
	defer {
		match.ssf3_offline_destroy(o)
		free(o)
	}

	testing.expect_value(t, o.arena.ready, true)
	map_name := utils.short_string_text(&o.state.map_name)
	info, known := sim.fight_map_by_name(map_name)
	testing.expectf(t, known, "offline training picks one of the four fight maps, got %q", map_name)
	testing.expect(t, utils.short_string_text(&o.arena.map_name) == map_name, "the arena loads the picked map")
	testing.expectf(t, strings.contains(o.arena.polymap.name, info.title) || strings.contains(strings.to_lower(o.arena.polymap.name, context.temp_allocator), strings.to_lower(info.title, context.temp_allocator)),
		"the loaded map is %s, got %q", info.title, o.arena.polymap.name)
	testing.expect(t, len(o.arena.polymap.polygons) > 30, "the real map's polygons are loaded")
	weapons := 0
	for &thing in o.arena.world.things do if thing.kind == .Weapon do weapons += 1
	testing.expectf(t, weapons > 0, "some weapons are already on the floor, got %d", weapons)
	testing.expect(t, o.arena.polymap.jet_fuel > 0, "the real map's jet fuel is kept")
	testing.expect_value(t, o.arena.world.rules.downroll, true)
	testing.expect_value(t, o.arena.world.motion_scale, f32(1))
	testing.expect_value(t, o.arena.world.jump_scale, f32(1))
	testing.expect_value(t, o.arena.world.side_jump_scale, f32(1))

	// The gostek starts high over its stage start under a parachute, and the frame carries
	// map coordinates.
	frame := match.ssf3_offline_frame_of(o)
	testing.expect(t, o.frame.fighters[0].slot == 0 && !o.frame.fighters[1].active, "the player starts alone with zero bots")
	testing.expect(t, frame.fighters[0].x != 500, "not the old flat 0..2000 stage")
	testing.expectf(t, abs(frame.fighters[0].x - info.starts[0].x * sim.FIGHT_MAP_SCALE) < 80.0, "the player starts at %s's stage start", info.title)
	testing.expect(t, frame.fighters[0].parachute, "the starting frame hangs from a parachute")
	testing.expect(t, frame.fighters[0].y < info.starts[0].y - 150.0, "the player starts high in the sky")

	// Core movement on the map.
	for _ in 0 ..< 900 {
		match.ssf3_offline_step(o)
		if o.fighters[0].grounded do break
	}
	testing.expect(t, o.fighters[0].grounded, "the champion lands on the fight map's polygons")
	x0 := o.fighters[0].x
	o.fighters[0].input = {dir = net.SSF3_INPUT_RIGHT}
	for _ in 0 ..< 25 do match.ssf3_offline_step(o)
	testing.expect(t, o.fighters[0].x != x0, "the champion moves across the map")
	o.fighters[0].input = {}

	// Old attack/power buttons do nothing: no attack state, no deaths, no projectiles.
	o.fighters[0].input = {
		dir     = net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_DOWN,
		buttons = net.SSF3_INPUT_LIGHT | net.SSF3_INPUT_HEAVY | net.SSF3_INPUT_BLOCK | net.SSF3_INPUT_SECONDARY,
		extra   = net.SSF3_INPUT_JET | net.SSF3_INPUT_KICK,
	}
	for _ in 0 ..< 12 do match.ssf3_offline_step(o)
	testing.expect_value(t, o.fighters[0].health, i32(100))
	frame = match.ssf3_offline_frame_of(o)
	for &ff in frame.fighters do testing.expect_value(t, ff.attack, net.SSF3_Attack.None)
	for &p in frame.projectiles do testing.expect(t, !p.active, "offline Fight Game has no projectiles")

	// The Bloody_Deadly floor kills like Soldat; a stock is lost and the player respawns
	// in the sky over the map centre under a parachute, with the 5s spawn shield.
	deadly: Maybe(res.Polygon) = nil
	for poly in o.arena.polymap.polygons {
		if poly.type == .Bloody_Deadly {
			deadly = poly
			break
		}
	}
	testing.expect(t, deadly != nil, "the fight map has a Bloody_Deadly floor")
	if poly, ok := deadly.?; ok {
		centre := (poly.vertices[0] + poly.vertices[1] + poly.vertices[2]) / 3
		core := &o.arena.world.soldiers[0]
		core.body.pos = centre
		core.body.old_pos = centre
		core.body.velocity = {}
		core.body.on_ground = false
		o.fighters[0].health = 100
		match.ssf3_offline_step(o)
		testing.expect_value(t, o.fighters[0].health, i32(0))
		testing.expect_value(t, o.fighters[0].lives, u8(2))
		testing.expect_value(t, o.fighters[0].respawn_ticks, sim.FIGHT_RESPAWN_TICKS)
		// Five seconds pass before the sky respawn.
		for _ in 0 ..< sim.FIGHT_RESPAWN_TICKS {
			match.ssf3_offline_step(o)
			if o.fighters[0].respawn_ticks == 0 do break
		}
		testing.expect_value(t, o.fighters[0].respawn_ticks, 0)
		testing.expect_value(t, o.fighters[0].health, i32(100))
		testing.expectf(t, o.fighters[0].y < info.starts[0].y - 150.0, "the player respawns high in the sky, not at the stage start")
		testing.expect_value(t, o.fighters[0].shield_ticks, sim.FIGHT_RESPAWN_SHIELD_TICKS)
		testing.expect(t, o.fighters[0].state != .KO, "practice carries on after the KO")
		parachutes := 0
		for &thing in o.arena.world.things {
			if thing.kind == .Parachute do parachutes += 1
		}
		testing.expect(t, parachutes > 0, "the respawn has a parachute")
		testing.expectf(t, o.fighters[0].parachute, "%s: the frame carries the parachute flag", map_name)
	}
}

// The Fight Game camera auto-zooms from the distance between the two fighters: close
// fighters give a much larger gostek (high zoom, no upper cap), far ones a smaller one.
@(test)
ssf3_auto_zoom_follows_fighter_distance :: proc(t: ^testing.T) {
	base_w, base_h, base_zoom: f32 = 640, 480, 1.0
	close := match.ssf3_auto_zoom(base_w, base_h, base_zoom, 0, 0)
	near := match.ssf3_auto_zoom(base_w, base_h, base_zoom, 100, 0)
	mid := match.ssf3_auto_zoom(base_w, base_h, base_zoom, 700, 0)
	far := match.ssf3_auto_zoom(base_w, base_h, base_zoom, 1600, 100)
	testing.expect(t, close > near && near > mid && mid > far, "zoom falls as the fighters move apart")
	testing.expectf(t, close > 4.0, "fighters at the same spot zoom in tight for detail, got %v", close)
	testing.expectf(t, near > 2.0, "fighters close together stay zoomed right in, got %v", near)
	testing.expectf(t, far < 0.35, "far fighters pull the view far back, got %v", far)
	// Vertical separation alone also drives the zoom through the same distance.
	vertical := match.ssf3_auto_zoom(base_w, base_h, base_zoom, 0, 300)
	horizontal := match.ssf3_auto_zoom(base_w, base_h, base_zoom, 300, 0)
	testing.expect_value(t, vertical, horizontal)
}

// Practice's bots are active fighters, join the frame and fight: they move from their
// starts and someone takes damage or loses a stock.
@(test)
ssf3_offline_practice_bots_fight :: proc(t: ^testing.T) {
	g := new(sim.Game)
	defer {
		sim.game_destroy(g)
		free(g)
	}
	testing.expect(t, sim.game_init(g, sim.DEFAULT_GAME_SETTINGS, authority = false))
	o := new(match.Ssf3_Offline)
	testing.expect(t, match.ssf3_offline_start(o, &g.resources, "P1", .Ryu, 3))
	defer {
		match.ssf3_offline_destroy(o)
		free(o)
	}
	testing.expect_value(t, o.bot_count, 3)
	testing.expect_value(t, o.state.roster_count, u8(4))
	frame := match.ssf3_offline_frame_of(o)
	for i in 0 ..< 4 {
		testing.expectf(t, frame.fighters[i].active, "fighter %d is active in practice", i)
		testing.expect_value(t, frame.fighters[i].slot, u8(i))
	}
	start: [4]f32
	for i in 0 ..< 4 do start[i] = o.fighters[i].x
	moved, hurt := false, false
	for _ in 0 ..< 1800 {
		match.ssf3_offline_step(o)
		for i in 1 ..< 4 {
			if abs(o.fighters[i].x - start[i]) > 20 do moved = true
		}
		for i in 0 ..< 4 {
			if o.fighters[i].health < 100 || o.fighters[i].lives < 3 do hurt = true
		}
		if moved && hurt do break
	}
	testing.expectf(t, moved, "%s: bots move from their starts", utils.short_string_text(&o.map_name))
	testing.expectf(t, hurt, "%s: bots and/or the player take damage", utils.short_string_text(&o.map_name))
}
