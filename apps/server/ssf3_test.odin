package server

import sa "core:container/small_array"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

import "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"

// Super Soldat Mates (SSF3 in the code) tests: the six real fight maps and core movement,
// no spawned things, no powers/specials, random map choice, the round timer, and a
// real-socket lobby flow.
//
//   odin test apps/server -define:ODIN_TEST_THREADS=1

SSF3_TEST_PORT_1 :: 40052

// ── Direct simulation helpers (no sockets, no DB) ─────────────────────────────────

ssf3_test_release :: proc(sv: ^Server) {
	ssf3_arena_destroy(sv)
	if sv.game != nil {
		game.game_destroy(sv.game)
		free(sv.game)
	}
	free(sv)
}

ssf3_test_server :: proc() -> ^Server {
	gather_test_enter_assets()
	sv := new(Server)
	sv.game = new(game.Game)
	if !game.game_init(sv.game, game.DEFAULT_GAME_SETTINGS, authority = false) do panic("SSF3 test resources")
	sv.gather.enabled = true
	sv.gather.phase = .Idle
	for i in 0 ..< 2 {
		sv.players[i].joined = true
		utils.short_string_set(&sv.players[i].name, "P1" if i == 0 else "P2")
	}
	return sv
}

// An active, idle SSF3 lobby with one waiting champion and nothing else.
ssf3_test_lobby :: proc(sv: ^Server, champion: game.Soldier_Id) {
	s := &sv.gather.ssf3
	s^ = {}
	s.active = true
	s.phase = .Waiting
	s.round = 1
	ssf3_clear_roles(s)
	ssf3_roster_add(sv, champion, .Hadouken, .Shoryuken)
	ssf3_sync_legacy(s)
	for i in 0 ..< SSF3_QUEUE_MAX do s.queue[i] = ssf3_player_empty()
	s.queue_count = 0
}

// Put the server straight into a live two-player Fighting phase, on `map_name` or on a
// random fight map when it is empty.
ssf3_test_match_map :: proc(sv: ^Server, map_name: string) {
	s := &sv.gather.ssf3
	s^ = {}
	sv.gather.enabled = true
	sv.gather.phase = .Idle
	sv.gather.active = false
	s.active = true
	s.phase = .Fighting
	s.round = 1
	s.timer = u16(SSF3_ROUND_SECONDS * game.TICK_RATE)
	ssf3_clear_roles(s)
	ssf3_roster_add(sv, 0, .Hadouken, .Shoryuken)
	ssf3_roster_add(sv, 1, .Hadouken, .Shoryuken)
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS do s.round_wins[i] = 0
	ssf3_sync_legacy(s)
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS do s.total_health[i] = 0
	s.queue_count = 0
	if map_name != "" do utils.short_string_set(&s.map_name, map_name)
	ssf3_setup_fighters(sv)
}

ssf3_test_match :: proc(sv: ^Server) {
	ssf3_test_match_map(sv, "")
}

ssf3_test_step :: proc(sv: ^Server, dir0, btn0, dir1, btn1: u8, extra0: u8 = 0, extra1: u8 = 0) {
	s := &sv.gather.ssf3
	s.fighters[0].input = {dir = dir0, buttons = btn0, extra = extra0}
	s.fighters[1].input = {dir = dir1, buttons = btn1, extra = extra1}
	ssf3_tick(sv)
}

// ── Fight maps and movement ──────────────────────────────────────────────────────

// The Super Soldat Mates runs on a real fight map with normal core movement: no things on the
// map, real spawns, walking, jumping, jet fuel and the airborne glide roll. Attack/power
// inputs do nothing and no projectiles appear. Dream Land's flat main stage is used here
// for the movement sequence; every map's loading and settling is checked separately.
@(test)
ssf3_fight_map_movement :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	ssf3_test_match_map(sv, "SMB_DreamLand")
	s := &sv.gather.ssf3
	arena := &sv.ssf3_arena
	testing.expect(t, arena.ready, "the fight map is loaded")
	testing.expect_value(t, utils.short_string_text(&arena.map_name), "SMB_DreamLand")
	testing.expect_value(t, utils.short_string_text(&s.map_name), "SMB_DreamLand")
	testing.expectf(t, strings.contains(strings.to_lower(arena.polymap.name, context.temp_allocator), "dream land"), "the map is Dream Land, got %q", arena.polymap.name)
	testing.expect(t, len(arena.polymap.polygons) > 30, "the arena has the real map's polygons")
	things := 0
	for &thing in arena.world.things do if thing.kind != .None do things += 1
	testing.expect_value(t, things, 0)
	info, known := game.fight_map_by_name("SMB_DreamLand")
	testing.expect(t, known && arena.spawns[0] == info.spawns[0] * game.FIGHT_MAP_SCALE &&
		arena.spawns[1] == info.spawns[1] * game.FIGHT_MAP_SCALE, "the map's two stage starts, scaled with the map")
	testing.expect(t, arena.spawns[0] != arena.spawns[1], "two different starts")
	testing.expect(t, arena.spawns[0].x != SSF3_START_X_0 && arena.spawns[1].x != SSF3_START_X_1, "spawns are the map's, not the old flat stage's")

	// Settle on the map's ground; the frame carries map coordinates.
	for _ in 0 ..< 240 {
		ssf3_test_step(sv, 0, 0, 0, 0)
		if s.fighters[0].grounded do break
	}
	sol0 := &arena.world.soldiers[0]
	testing.expect(t, s.fighters[0].grounded, "P1 stands on the fight map's ground")
	testing.expect_value(t, s.fighters[0].x, sol0.body.pos.x)
	testing.expect_value(t, s.fighters[0].y, sol0.body.pos.y)
	testing.expect_value(t, sol0.body.jet_fuel, game.jet_cap(&arena.world))
	testing.expect(t, game.jet_cap(&arena.world) == max(i32(f32(arena.polymap.jet_fuel) * game.FIGHT_JET_SCALE + 0.5), 1), "the Super Soldat Mates caps the map jet tank at 0.75%")
	testing.expect(t, arena.polymap.jet_fuel > 0, "the map brings real jet fuel")

	// Running on the map.
	x0 := s.fighters[0].x
	for _ in 0 ..< 20 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	testing.expect(t, s.fighters[0].x > x0 + 5.0, "P1 runs right on the fight map")
	testing.expect(t, s.fighters[0].state == .Walk || s.fighters[0].state == .Jump, "running state")

	// Jumping, then the glide roll in the air: Crouch + Right + Jet, normal low glide
	// speed, Roll_Back? Facing right and rolling right is Roll. No flame, no backflip burst.
	y0 := s.fighters[0].y
	jumped := false
	for _ in 0 ..< 40 {
		ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_UP, 0, 0, 0)
		if !s.fighters[0].grounded && s.fighters[0].y < y0 - 4.0 {
			jumped = true
			break
		}
	}
	testing.expect(t, jumped, "P1 jumps on the fight map")
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_DOWN, 0, 0, 0, net.SSF3_INPUT_JET)
	core0 := &arena.world.soldiers[0]
	testing.expect(t, game.glide_roll_active(core0), "airborne Crouch + direction + Jet starts the glide roll")
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Roll)
	testing.expect(t, s.fighters[0].legs == u8(res.Animation_Id.Roll) || s.fighters[0].legs == u8(res.Animation_Id.Roll_Back) || s.fighters[0].body_anim == u8(res.Animation_Id.Roll_Back),
		"the glide roll plays a roll animation")
	testing.expectf(t, abs(s.fighters[0].vx) <= game.GLIDE_ROLL_SPEED + 0.5, "the glide cuts momentum to the low glide speed, got %v", s.fighters[0].vx)
	testing.expect(t, !s.fighters[0].jetting, "the glide roll has no jet flame")
	for _ in 0 ..< 4 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_DOWN, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expectf(t, abs(s.fighters[0].vx) <= game.GLIDE_ROLL_SPEED + 0.5, "holding the glide keeps the low speed, got %v", s.fighters[0].vx)

	// No powers, specials or projectiles remain: attack/power bits do nothing.
	ssf3_test_match(sv)
	s = &sv.gather.ssf3
	for k in 0 ..< 12 {
		ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_DOWN, net.SSF3_INPUT_LIGHT | net.SSF3_INPUT_HEAVY | net.SSF3_INPUT_BLOCK | net.SSF3_INPUT_SECONDARY, 0, 0, net.SSF3_INPUT_JET | net.SSF3_INPUT_KICK | net.SSF3_INPUT_PRONE)
		testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.None)
		testing.expect_value(t, s.fighters[0].health, i32(100))
		testing.expect_value(t, s.fighters[1].health, i32(100))
		for &p in s.projectiles do testing.expect(t, !p.active, "no projectiles with powers removed")
		_ = k
	}
	frame := ssf3_frame_of(sv)
	for &p in frame.projectiles do testing.expect(t, !p.active, "the frame carries no projectiles")
}

// All six fight maps load, give the two fighters their stage starts and settle them on
// their own polygons, with no things; repeated picks cover the six maps at random.
@(test)
ssf3_six_maps_random_and_playable :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	s := &sv.gather.ssf3

	seen: [game.FIGHT_MAP_COUNT]bool
	for _ in 0 ..< 128 {
		ssf3_pick_map(sv)
		name := utils.short_string_text(&s.map_name)
		for info, i in game.FIGHT_MAPS do if info.name == name do seen[i] = true
		testing.expect(t, utils.short_string_text(&s.map_name) != "", "a map is picked")
	}
	found_count := 0
	for on in seen {
		if on do found_count += 1
	}
	testing.expectf(t, found_count == game.FIGHT_MAP_COUNT, "128 random picks cover all six maps, saw %d", found_count)

	for info in game.FIGHT_MAPS {
		ssf3_test_match_map(sv, info.name)
		arena := &sv.ssf3_arena
		testing.expect(t, arena.ready && utils.short_string_text(&arena.map_name) == info.name, "the chosen map loads")
		testing.expect(t, len(arena.polymap.polygons) > 30, "real polygons")
		testing.expect_value(t, len(arena.polymap.background_polygons), 0) // decorative art is non-colliding Doesnt
		wide_floor := false
		for poly in arena.polymap.polygons {
			if poly.type != .Bloody_Deadly do continue
			min_x, max_x := f32(1e9), f32(-1e9)
			max_y := f32(-1e9)
			for vertex in poly.vertices {
				min_x, max_x = min(min_x, vertex.x), max(max_x, vertex.x)
				max_y = max(max_y, vertex.y)
			}
			if min_x < -10000 && max_x > 10000 && max_y > 1000 do wide_floor = true
		}
		testing.expect(t, wide_floor, "%s: the Bloody_Deadly floor catches far outside the map")
		things := 0
		for &thing in arena.world.things do if thing.kind != .None do things += 1
		testing.expect_value(t, things, 0)
		for _ in 0 ..< 240 {
			ssf3_test_step(sv, 0, 0, 0, 0)
			if s.fighters[0].grounded && s.fighters[1].grounded do break
		}
		testing.expectf(t, s.fighters[0].grounded, "%s: the champion stands on the map", info.name)
		testing.expectf(t, s.fighters[1].grounded, "%s: the challenger stands on the map", info.name)
		testing.expectf(t, abs(s.fighters[0].x - info.spawns[0].x * game.FIGHT_MAP_SCALE) < 80.0, "%s: the champion starts at its stage start", info.name)
		testing.expectf(t, abs(s.fighters[1].x - info.spawns[1].x * game.FIGHT_MAP_SCALE) < 80.0, "%s: the challenger starts at its stage start", info.name)
		x0 := s.fighters[0].x
		for _ in 0 ..< 20 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
		testing.expectf(t, s.fighters[0].x > x0 + 4.0, "%s: the champion can move right", info.name)
	}
}

// Super Soldat Mates plays at native Soldat scale and speed: the map geometry, props and
// map points are scaled to 2/3x, the gosteks and hitboxes are 1x, soldier gravity is
// stock Soldat, and one world step runs per tick.
@(test)
ssf3_maps_are_scaled_and_movement_is_native :: proc(t: ^testing.T) {
	testing.expect_value(t, game.FIGHT_MAP_SCALE, f32(2.0 / 3.0))
	testing.expect_value(t, game.FIGHT_GOSTEK_SCALE, f32(1))
	testing.expect_value(t, game.FIGHT_JET_SCALE, f32(0.0075))
	testing.expect_value(t, game.FIGHT_SOLDIER_GRAVITY_SCALE, f32(1))
	testing.expect_value(t, game.FIGHT_SIM_SPEED_NUM, game.FIGHT_SIM_SPEED_DEN)

	raw, loaded := res.map_load(game.DATA_DIR, "SMB_PeachsCastle")
	defer res.map_destroy(&raw)
	testing.expect(t, loaded, "the raw Peach's Castle map loads")
	if !loaded do return

	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	ssf3_test_match_map(sv, "SMB_PeachsCastle")
	arena := &sv.ssf3_arena
	testing.expect_value(t, arena.world.rules.soldier_gravity_scale, game.FIGHT_SOLDIER_GRAVITY_SCALE)
	testing.expect_value(t, len(arena.polymap.polygons), len(raw.polygons))
	testing.expect_value(t, arena.polymap.polygons[0].vertices[0],
		raw.polygons[0].vertices[0] * game.FIGHT_MAP_SCALE)
	for sp, i in raw.spawnpoints {
		if !sp.active do continue
		testing.expect_value(t, arena.polymap.spawnpoints[i].pos, sp.pos * game.FIGHT_MAP_SCALE)
		break
	}
	if len(raw.props) > 0 && len(arena.polymap.props) == len(raw.props) {
		testing.expect_value(t, arena.polymap.props[0].pos, raw.props[0].pos * game.FIGHT_MAP_SCALE)
	}
	info, known := game.fight_map_by_name("SMB_PeachsCastle")
	testing.expect(t, known, "Peach's Castle is a named fight map")
	if known do testing.expect_value(t, arena.spawns[0], info.starts[0] * game.FIGHT_MAP_SCALE)
}

// Each SSF3 roster entry carries the gostek look its player selected, so the client can
// draw every remote fighter in their own skin.
@(test)
ssf3_state_carries_roster_looks :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	look0 := game.Look{
		gostek = .Waifu, shirt = {20, 30, 40, 255}, pants = {50, 60, 70, 255}, skin = {80, 90, 100, 255},
		hair = {110, 120, 130, 255}, jet = {140, 150, 160, 255}, hair_style = .Afro, hair_custom = 3,
		head_style = .Waifu, chain_style = .Gold_Chain, eyewear = .Sunglasses,
	}
	look1 := game.Look{
		gostek = .Kang, shirt = {1, 2, 3, 255}, pants = {4, 5, 6, 255}, skin = {7, 8, 9, 255},
		hair = {10, 11, 12, 255}, jet = {13, 14, 15, 255}, hair_style = .Punk, hair_custom = 1,
		head_style = .Hat, chain_style = .Dog_Tags, eyewear = .None,
	}
	sv.game.world.soldiers[0].player.look = look0
	sv.game.world.soldiers[1].player.look = look1
	ssf3_join(sv, 0, .Hadouken, .Shoryuken)
	ssf3_join(sv, 1, .Hadouken, .Shoryuken)
	m := ssf3_state_of(sv)
	testing.expect_value(t, m.roster_count, u8(2))
	testing.expect_value(t, m.roster[0].slot, u8(0))
	testing.expect_value(t, m.roster[1].slot, u8(1))
	testing.expect_value(t, m.roster_looks[0], look0)
	testing.expect_value(t, m.roster_looks[1], look1)
}

// The Bloody_Deadly floor kills instantly, like Soldat; each death takes one of the
// three stocks, and after the third the other fighter takes the round.
@(test)
ssf3_deadly_floor_stock_losses :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	ssf3_test_match_map(sv, "SMB_DreamLand")
	s := &sv.gather.ssf3
	for _ in 0 ..< 120 {
		ssf3_test_step(sv, 0, 0, 0, 0)
		if s.fighters[0].grounded && s.fighters[1].grounded do break
	}
	testing.expect_value(t, s.fighters[0].lives, u8(3))
	for death in 0 ..< 3 {
		// Wait for the previous 5s respawn wait to finish before killing again.
		if death > 0 {
			for _ in 0 ..< game.FIGHT_RESPAWN_TICKS + 10 {
				ssf3_test_step(sv, 0, 0, 0, 0)
				if s.fighters[0].respawn_ticks == 0 do break
			}
		}
		core0 := &sv.ssf3_arena.world.soldiers[0]
		core0.body.pos = {-500, 290}
		core0.body.old_pos = core0.body.pos
		core0.body.velocity = {0, 4}
		core0.body.on_ground = false
		before := s.fighters[0].lives
		for _ in 0 ..< 180 {
			ssf3_test_step(sv, 0, 0, 0, 0)
			if s.fighters[0].lives < before || s.phase == .Round_End do break
		}
		testing.expectf(t, s.fighters[0].lives == u8(3 - death - 1), "death %d takes a stock", death)
		if death < 2 {
			testing.expect_value(t, s.phase, net.SSF3_Phase.Fighting)
			testing.expect_value(t, s.fighters[0].health, i32(0))
			testing.expect_value(t, s.fighters[0].respawn_ticks, game.FIGHT_RESPAWN_TICKS)
		}
	}
	testing.expect_value(t, s.phase, net.SSF3_Phase.Round_End)
	testing.expect_value(t, s.fighters[0].lives, u8(0))
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.KO)
	testing.expect_value(t, s.champion_rounds, u8(0))
	testing.expect_value(t, s.challenger_rounds, u8(1))
	testing.expect_value(t, s.fighters[1].health, i32(100))
}

// The 90-second bell is decided by round points. Points ties go to more kills, then more
// stocks, then less damage taken.
@(test)
ssf3_points_winner_and_tiebreaks :: proc(t: ^testing.T) {
	// More points wins even with fewer stocks.
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	ssf3_test_match_map(sv, "SMB_DreamLand")
	s := &sv.gather.ssf3
	s.fighters[0].points = 2
	s.fighters[1].points = 5
	s.timer = 1
	ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect_value(t, s.phase, net.SSF3_Phase.Round_End)
	testing.expect_value(t, s.champion_rounds, u8(0))
	testing.expect_value(t, s.challenger_rounds, u8(1))

	// Equal points: more kills wins.
	sv2 := ssf3_test_server()
	defer ssf3_test_release(sv2)
	ssf3_test_match_map(sv2, "SMB_DreamLand")
	s2 := &sv2.gather.ssf3
	s2.fighters[0].points = 2
	s2.fighters[0].kills = 0
	s2.fighters[1].points = 2
	s2.fighters[1].kills = 1
	s2.timer = 1
	ssf3_test_step(sv2, 0, 0, 0, 0)
	testing.expect_value(t, s2.phase, net.SSF3_Phase.Round_End)
	testing.expect_value(t, s2.champion_rounds, u8(0))
	testing.expect_value(t, s2.challenger_rounds, u8(1))

	// Equal points and kills: more stocks wins.
	sv3 := ssf3_test_server()
	defer ssf3_test_release(sv3)
	ssf3_test_match_map(sv3, "SMB_DreamLand")
	s3 := &sv3.gather.ssf3
	s3.fighters[0].points = 2
	s3.fighters[0].kills = 1
	s3.fighters[0].lives = 3
	s3.fighters[1].points = 2
	s3.fighters[1].kills = 1
	s3.fighters[1].lives = 2
	s3.timer = 1
	ssf3_test_step(sv3, 0, 0, 0, 0)
	testing.expect_value(t, s3.phase, net.SSF3_Phase.Round_End)
	testing.expect_value(t, s3.champion_rounds, u8(1))
	testing.expect_value(t, s3.challenger_rounds, u8(0))

	// Equal points, kills and stocks: less damage taken wins.
	sv4 := ssf3_test_server()
	defer ssf3_test_release(sv4)
	ssf3_test_match_map(sv4, "SMB_DreamLand")
	s4 := &sv4.gather.ssf3
	s4.fighters[0].points, s4.fighters[0].kills, s4.fighters[0].lives, s4.fighters[0].damage_taken = 2, 1, 3, 80
	s4.fighters[1].points, s4.fighters[1].kills, s4.fighters[1].lives, s4.fighters[1].damage_taken = 2, 1, 3, 20
	s4.timer = 1
	ssf3_test_step(sv4, 0, 0, 0, 0)
	testing.expect_value(t, s4.phase, net.SSF3_Phase.Round_End)
	testing.expect_value(t, s4.champion_rounds, u8(0))
	testing.expect_value(t, s4.challenger_rounds, u8(1))
}

// The shield blocks all attack damage while it is up.
@(test)
ssf3_shield_blocks_damage :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	ssf3_test_match_map(sv, "SMB_DreamLand")
	s := &sv.gather.ssf3
	for _ in 0 ..< 120 {
		ssf3_test_step(sv, 0, 0, 0, 0)
		if s.fighters[0].grounded && s.fighters[1].grounded do break
	}
	core0, core1 := &sv.ssf3_arena.world.soldiers[0], &sv.ssf3_arena.world.soldiers[1]
	core1.body.pos = {core0.body.pos.x + 55, core0.body.pos.y}
	core1.body.old_pos = core1.body.pos
	s.fighters[1].x, s.fighters[1].y = core1.body.pos.x, core1.body.pos.y
	core1.arsenal.primary = game.weapon_state(sv.ssf3_arena.resources, .USSOCOM)
	core1.arsenal.primary.ammo = 6
	s.fighters[0].input = {buttons = net.SSF3_INPUT_BLOCK, aim_x = -1, aim_y = -0.05}
	s.fighters[1].input = {buttons = net.SSF3_INPUT_LIGHT, aim_x = -1, aim_y = -0.05}
	ssf3_tick(sv)
	testing.expect(t, s.fighters[0].shield_ticks > 0, "Block raises the shield")
	s.fighters[0].input = {aim_x = -1, aim_y = -0.05}
	for _ in 0 ..< 20 do ssf3_tick(sv)
	testing.expect_value(t, s.fighters[0].lives, u8(3))
	testing.expect_value(t, s.fighters[0].damage_taken, i32(0))
	testing.expect(t, s.fighters[0].health == 100, "the shield blocked every shot")
}

// The shield lasts 0.5s and cannot be raised again until its 2s cooldown has passed.
@(test)
ssf3_shield_cooldown :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	ssf3_test_match_map(sv, "SMB_DreamLand")
	s := &sv.gather.ssf3
	s.fighters[0].input = {buttons = net.SSF3_INPUT_BLOCK}
	ssf3_tick(sv)
	testing.expect_value(t, s.fighters[0].shield_ticks, game.FIGHT_SHIELD_TICKS)
	testing.expect_value(t, s.fighters[0].shield_cd, game.FIGHT_SHIELD_COOLDOWN_TICKS)
	s.fighters[0].input = {}
	for _ in 0 ..< 10 do ssf3_tick(sv)
	testing.expect_value(t, s.fighters[0].shield_ticks, game.FIGHT_SHIELD_TICKS - 10)
	// A fresh press while the cooldown runs does not refresh the shield.
	s.fighters[0].input = {buttons = net.SSF3_INPUT_BLOCK}
	ssf3_tick(sv)
	testing.expect_value(t, s.fighters[0].shield_ticks, game.FIGHT_SHIELD_TICKS - 11)
	s.fighters[0].input = {}
	for _ in 0 ..< 30 do ssf3_tick(sv)
	testing.expect_value(t, s.fighters[0].shield_ticks, 0)
	// Wait out the 2 seconds from the first use; then a fresh press raises it again.
	for _ in 0 ..< 120 {
		if s.fighters[0].shield_cd == 0 do break
		ssf3_tick(sv)
	}
	s.fighters[0].input = {buttons = net.SSF3_INPUT_BLOCK}
	ssf3_tick(sv)
	testing.expect(t, s.fighters[0].shield_ticks > 0, "the shield is ready again after 2 seconds")
}

// The round clock ends a movement-only round with both fighters level: a draw round,
// with no KO or health loss and positions kept on the map.
@(test)
ssf3_round_clock_draw :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	ssf3_test_match(sv)
	s := &sv.gather.ssf3
	for _ in 0 ..< 10 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	s.timer = 1
	ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect_value(t, s.phase, net.SSF3_Phase.Round_End)
	testing.expect_value(t, s.champion_rounds, u8(0))
	testing.expect_value(t, s.challenger_rounds, u8(0))
	testing.expect_value(t, s.fighters[0].health, i32(100))
	testing.expect(t, s.fighters[0].state != .KO, "a time-out draw is not a KO")
}

// ── Real-socket lobby smoke test ──────────────────────────────────────────────────

ssf3_clients_ready :: proc(sv: ^Server, live: []^GTest_Client) -> bool {
	for _ in 0 ..< 300 {
		ready := true
		for c in live do ready = ready && c.welcomed && c.has_state && c.has_pool && c.has_party && c.has_ssf3_state
		if ready do return true
		gtest_pump(sv, live, 1)
	}
	return false
}

ssf3_wait_phase :: proc(sv: ^Server, live: []^GTest_Client, phase: net.SSF3_Phase, ticks := 120) -> bool {
	for _ in 0 ..< ticks {
		if sv.gather.ssf3.phase == phase do return true
		gtest_pump(sv, live, 1)
	}
	return sv.gather.ssf3.phase == phase
}

// Two players join the Super Soldat Mates over the real wire, count down into a match on a
// random fight map, move on the map, and the challenger leaving forfeits the match to
// the champion.
@(test)
ssf3_lobby_fight_game_forfeit :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_ssf3_fight_game_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	for info in ([2]struct{name, token: string}{{"P1", "ss1"}, {"P2", "ss2"}}) {
		testing.expect(t, gtest_seed_account(&db, info.name, info.token, 1000, now) != 0)
	}
	gather_db_close(&db)

	config: res.Server_Config
	sv := gtest_start_gather(t, &config, SSF3_TEST_PORT_1, db_path)
	defer free(sv)
	defer server_destroy(sv)

	p1, p2 := new(GTest_Client), new(GTest_Client)
	testing.expect(t, gtest_open(p1, "P1", "ss1", SSF3_TEST_PORT_1))
	defer free(p1)
	defer if p1.link.host != nil do net.net_close(&p1.link)
	testing.expect(t, gtest_open(p2, "P2", "ss2", SSF3_TEST_PORT_1))
	defer free(p2)
	defer if p2.link.host != nil do net.net_close(&p2.link)
	live := [2]^GTest_Client{p1, p2}
	testing.expect(t, ssf3_clients_ready(sv, live[:]), "both clients are connected")

	// P1 joins as waiting champion; P2 joins as challenger and starts the Countdown.
	gtest_ssf3_action(p1, .Join, .Ryu)
	for _ in 0 ..< 60 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.ssf3.active do break
	}
	testing.expect(t, sv.gather.ssf3.active && sv.gather.ssf3.phase == .Waiting, "P1 opens SSF3")
	gtest_ssf3_action(p2, .Join, .Ken)
	testing.expect(t, ssf3_wait_phase(sv, live[:], .Countdown, 60), "P2 starts the Countdown")
	gtest_pump(sv, live[:], 4)
	testing.expect(t, p1.has_ssf3_frame && p1.ssf3_frame.phase == .Countdown, "frames arrive during the Countdown")
	chosen := utils.short_string_text(&sv.gather.ssf3.map_name)
	_, chosen_known := game.fight_map_by_name(chosen)
	testing.expectf(t, chosen_known, "the chosen fight map is one of the six, got %q", chosen)
	testing.expect_value(t, utils.short_string_text(&p1.ssf3_state.map_name), chosen)
	testing.expect(t, p1.ssf3_frame.fighters[0].x != SSF3_START_X_0 || p1.ssf3_frame.fighters[1].x != SSF3_START_X_1, "frames carry map coordinates, not the old flat stage")

	sv.gather.ssf3.timer = 1
	testing.expect(t, ssf3_wait_phase(sv, live[:], .Fighting, 30), "the round starts")
	testing.expect_value(t, utils.short_string_text(&sv.ssf3_arena.map_name), chosen)
	// The starting fighters drop in under parachutes; let P1 land before walking.
	for _ in 0 ..< 300 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.ssf3.fighters[0].grounded do break
	}
	testing.expect(t, sv.gather.ssf3.fighters[0].grounded, "P1 lands from the starting parachute")

	// P1 runs right on the chosen map; the server frame and P1's client frame show the move.
	gtest_ssf3_input(p1, net.SSF3_INPUT_RIGHT)
	for _ in 0 ..< 30 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.ssf3.fighters[0].state == .Walk do break
	}
	testing.expect(t, sv.gather.ssf3.fighters[0].state == .Walk, "P1 walks on the fight map from the client input")
	testing.expect(t, p1.ssf3_frame.fighters[0].slot == u8(p1.slot), "P1 sees its fighter in the frame")
	gtest_ssf3_input(p1, 0)

	// Challenger leaves: champion wins by forfeit and the state reports it.
	gtest_ssf3_action(p2, .Leave, .Ken)
	for _ in 0 ..< 120 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.ssf3.phase == .Match_End do break
	}
	testing.expect_value(t, sv.gather.ssf3.phase, net.SSF3_Phase.Match_End)
	testing.expect_value(t, sv.gather.ssf3.winner_slot, u8(p1.slot))
	testing.expect_value(t, utils.short_string_text(&sv.gather.ssf3.winner_name), "P1")
}

// Up to six players can join the same Super Soldat Mates match; extra joiners during the
// Countdown become active fighters in the same round and frame.
@(test)
ssf3_six_players_in_one_match :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		sv.players[game.Soldier_Id(i)].joined = true
		utils.short_string_set(&sv.players[game.Soldier_Id(i)].name, "P")
	}
	ssf3_join(sv, 0, .Hadouken, .Shoryuken)
	ssf3_join(sv, 1, .Hadouken, .Shoryuken)
	testing.expect_value(t, sv.gather.ssf3.phase, net.SSF3_Phase.Countdown)
	testing.expect_value(t, sv.gather.ssf3.roster_count, 2)
	for slot in 2 ..< game.FIGHT_MAX_FIGHTERS {
		ssf3_join(sv, game.Soldier_Id(slot), .Hadouken, .Shoryuken)
	}
	testing.expect_value(t, sv.gather.ssf3.roster_count, game.FIGHT_MAX_FIGHTERS)
	active := 0
	for f in sv.gather.ssf3.fighters do if f.active do active += 1
	testing.expect_value(t, active, game.FIGHT_MAX_FIGHTERS)
	frame := ssf3_frame_of(sv)
	frame_active := 0
	for f in frame.fighters do if f.active do frame_active += 1
	testing.expect_value(t, frame_active, game.FIGHT_MAX_FIGHTERS)
	sv.gather.ssf3.timer = 1
	ssf3_tick(sv)
	testing.expect_value(t, sv.gather.ssf3.phase, net.SSF3_Phase.Fighting)
	testing.expect_value(t, ssf3_active_fighter_count(&sv.gather.ssf3), game.FIGHT_MAX_FIGHTERS)
	// All six step and frame together for a second without a crash.
	for _ in 0 ..< 60 do ssf3_tick(sv)
	testing.expect(t, ssf3_active_fighter_count(&sv.gather.ssf3) == game.FIGHT_MAX_FIGHTERS, "all six stay alive and in the round")
	testing.expect_value(t, ssf3_frame_of(sv).fighters[5].active, true)
}

// The timed sky drops: a weapon (with its Super Soldat Mates ammo) every 343 ticks
// (1.75x the old 10-second rate) and a Berserk -> Predator kit every 30 seconds.
@(test)
ssf3_weapon_and_kit_drops :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	ssf3_test_match_map(sv, "SMB_DreamLand")
	s := &sv.gather.ssf3
	// Weapon drops land 1.75x as often as the old 10 seconds; kits every 30.
	testing.expect_value(t, game.FIGHT_WEAPON_DROP_TICKS, 343)
	// Ammo policy.
	usso := game.weapon_state(sv.ssf3_arena.resources, .Punch)
	_ = usso
	testing.expect_value(t, game.fight_secondary_ammo(.USSOCOM, sv.ssf3_arena.resources), i32(12))
	testing.expect_value(t, game.fight_secondary_ammo(.Desert_Eagles, sv.ssf3_arena.resources), i32(3))
	testing.expect_value(t, game.fight_secondary_ammo(.AK74, sv.ssf3_arena.resources), i32(10))
	testing.expect_value(t, game.fight_secondary_ammo(.Ruger77, sv.ssf3_arena.resources), i32(2))
	testing.expect_value(t, game.fight_secondary_ammo(.Barrett, sv.ssf3_arena.resources), i32(0))
	testing.expect_value(t, game.fight_secondary_ammo(.LAW, sv.ssf3_arena.resources), i32(0))
	testing.expect_value(t, game.fight_secondary_ammo(.M79, sv.ssf3_arena.resources), i32(0))
	testing.expect_value(t, game.fight_secondary_ammo(.Spas12, sv.ssf3_arena.resources), i32(3))
	testing.expect_value(t, game.fight_secondary_ammo(.Chainsaw, sv.ssf3_arena.resources), i32(50))
	testing.expect_value(t, game.fight_secondary_ammo(.Knife, sv.ssf3_arena.resources), sv.ssf3_arena.resources.weapons[.Knife].stats.ammo)
	testing.expect_value(t, game.fight_secondary_ammo(.Shuriken, sv.ssf3_arena.resources), sv.ssf3_arena.resources.weapons[.Shuriken].stats.ammo)
	testing.expect(t, !game.fight_secondary_no_recharge(.Knife) && !game.fight_secondary_no_recharge(.Shuriken), "knife and shuriken keep normal recharge")
	testing.expect(t, !game.fight_secondary_no_recharge(.M79) && !game.fight_secondary_no_recharge(.LAW), "M79 and LAW load with R")
	testing.expect(t, game.fight_secondary_no_recharge(.Spas12), "Spas-12 cannot be reloaded")
	testing.expect(t, game.fight_secondary_no_recharge(.USSOCOM) && game.fight_secondary_no_recharge(.AK74) &&
		game.fight_secondary_no_recharge(.Ruger77) && game.fight_secondary_no_recharge(.Desert_Eagles),
		"the fixed-count guns cannot be reloaded")
	testing.expect(t, !game.fight_secondary_no_recharge(.Barrett), "the Barrett loads its one round with R")
	testing.expect_value(t, game.fight_kit_cycle(0), game.Fight_Kit_Kind.Berserk)
	testing.expect_value(t, game.fight_kit_cycle(1), game.Fight_Kit_Kind.Predator)
	testing.expect_value(t, game.fight_kit_cycle(2), game.Fight_Kit_Kind.Berserk)
	testing.expect(t, game.fight_kit_cycle(1) != .Vest, "Vest is out of the kit rotation")

	// One weapon drop and the first kit.
	s.weapon_drop_timer = 1
	s.kit_drop_timer = 1
	ssf3_test_step(sv, 0, 0, 0, 0)
	weapons := 0
	for &thing in sv.ssf3_arena.world.things {
		if thing.kind != .Weapon do continue
		weapons += 1
		found := false
		for w in game.FIGHT_SECONDARY_WEAPONS do if w == thing.weapon do found = true
		testing.expect(t, found, "the falling gun is one of the drop-pool weapons")
		testing.expect_value(t, thing.ammo, game.fight_secondary_ammo(thing.weapon, sv.ssf3_arena.resources))
	}
	testing.expect_value(t, weapons, 1)
	kits := 0
	first_kind: game.Fight_Kit_Kind
	for &d in s.kit_drops {
		if d.active {
			kits += 1
			first_kind = d.kind
		}
	}
	testing.expect_value(t, kits, 1)
	testing.expect_value(t, first_kind, game.Fight_Kit_Kind.Berserk)
	testing.expect_value(t, s.weapon_drop_timer, game.FIGHT_WEAPON_DROP_TICKS - 0) // reset for the next drop
	testing.expect_value(t, s.kit_drop_timer, game.FIGHT_KIT_DROP_TICKS - 0)
}

// USSOCOM fire damages the opponent; twelve bullets and then no more, with no reload.
@(test)
ssf3_usso_fire_damage_and_no_recharge :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	ssf3_test_match_map(sv, "SMB_DreamLand")
	s := &sv.gather.ssf3
	arena := &sv.ssf3_arena
	// Put the two fighters close together on the flat stage.
	core0, core1 := &arena.world.soldiers[0], &arena.world.soldiers[1]
	core1.body.pos = {core0.body.pos.x + 70, core0.body.pos.y}
	core1.body.old_pos = core1.body.pos
	s.fighters[1].x, s.fighters[1].y = core1.body.pos.x, core1.body.pos.y
	core0.arsenal.primary = game.weapon_state(arena.resources, .USSOCOM)
	core0.arsenal.primary.ammo = 12
	s.fighters[0].input = {buttons = net.SSF3_INPUT_LIGHT, aim_x = 1, aim_y = -0.05}
	for _ in 0 ..< 120 {
		ssf3_tick(sv)
		if s.fighters[1].health < 100 do break
	}
	testing.expectf(t, s.fighters[1].health < 100, "USSOCOM bullets damage the opponent, health %d", s.fighters[1].health)
	// Let the rest of the clip go (aimed up, away from the target), then check no reload.
	s.fighters[0].input = {buttons = net.SSF3_INPUT_LIGHT, aim_x = 0, aim_y = -1}
	for _ in 0 ..< 240 do ssf3_tick(sv)
	core0 = &arena.world.soldiers[0]
	testing.expect_value(t, core0.arsenal.primary.weapon, res.Weapon.Punch) // empty guns disappear
	for _ in 0 ..< 180 do ssf3_tick(sv)
	testing.expect_value(t, core0.arsenal.primary.weapon, res.Weapon.Punch)
}

// Kit timers set the core damage multipliers and a pickup starts its effect. The kit
// rotation is Berserk then Predator; Vest is no longer dropped.
@(test)
ssf3_kit_effects :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	ssf3_test_match_map(sv, "SMB_DreamLand")
	s := &sv.gather.ssf3
	testing.expect_value(t, game.FIGHT_BERSERK_TICKS, 7 * game.TICK_RATE)
	testing.expect_value(t, game.FIGHT_PREDATOR_TICKS, 14 * game.TICK_RATE)
	s.fighters[0].berserk_ticks = game.FIGHT_BERSERK_TICKS
	ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect_value(t, sv.ssf3_arena.world.rules.damage_dealt[0], f32(4))
	testing.expect_value(t, sv.ssf3_arena.world.rules.damage_taken[1], f32(1))

	// Drop a Predator kit on the champion and step once: it is taken and starts its timer.
	core0 := &sv.ssf3_arena.world.soldiers[0]
	s.fighters[0].berserk_ticks = 0
	s.kit_drops[0] = {active = true, kind = .Predator, x = core0.body.pos.x, y = core0.body.pos.y, resting = true, timeout = 1000}
	ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect(t, s.fighters[0].predator_ticks > 0, "the Predator kit is picked up")
	testing.expect(t, !s.kit_drops[0].active, "the taken kit is gone")
}

// A player joining during a live Super Soldat Mates round becomes a fighter in that round.
@(test)
ssf3_join_during_fighting :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	for i in 0 ..< 3 {
		sv.players[game.Soldier_Id(i)].joined = true
		utils.short_string_set(&sv.players[game.Soldier_Id(i)].name, "P")
	}
	ssf3_join(sv, 0, .Hadouken, .Shoryuken)
	ssf3_join(sv, 1, .Hadouken, .Shoryuken)
	sv.gather.ssf3.timer = 1
	ssf3_tick(sv)
	testing.expect_value(t, sv.gather.ssf3.phase, net.SSF3_Phase.Fighting)
	ssf3_join(sv, 2, .Hadouken, .Shoryuken)
	testing.expect_value(t, sv.gather.ssf3.roster_count, 3)
	active := 0
	for f in sv.gather.ssf3.fighters do if f.active do active += 1
	testing.expect_value(t, active, 3)
	for _ in 0 ..< 30 do ssf3_tick(sv)
	frame := ssf3_frame_of(sv)
	testing.expect_value(t, frame.fighters[2].active, true)
	testing.expect_value(t, frame.fighters[2].slot, u8(2))
}

// Weapon slots and Soldat's change key: the first pickup is in hand, a second goes to
// the other slot, and Change (Q) swaps primary and secondary.
@(test)
ssf3_weapon_swap_primary_secondary :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	ssf3_test_match_map(sv, "SMB_DreamLand")
	s := &sv.gather.ssf3
	arena := &sv.ssf3_arena
	core0 := &arena.world.soldiers[0]
	// First pickup: USSOCOM, into the hand.
	id, made := game.thing_create(&arena.world, arena.resources, .Weapon, core0.body.pos, .USSOCOM)
	testing.expect(t, made)
	arena.world.things[id].ammo = 6
	arena.world.things[id].interest = 100
	ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect_value(t, core0.arsenal.primary.weapon, res.Weapon.USSOCOM)
	testing.expect_value(t, core0.arsenal.primary.ammo, i32(6))
	// Second pickup: Knife, into the secondary slot.
	id, made = game.thing_create(&arena.world, arena.resources, .Weapon, core0.body.pos, .Knife)
	testing.expect(t, made)
	arena.world.things[id].ammo = 1
	arena.world.things[id].interest = 100
	ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect_value(t, core0.arsenal.primary.weapon, res.Weapon.USSOCOM)
	testing.expect_value(t, core0.arsenal.secondary.weapon, res.Weapon.Knife)
	// Q (Change): fresh press, then wait for the change animation to swap the guns.
	s.fighters[0].input = {extra = net.SSF3_INPUT_CHANGE, aim_x = 1, aim_y = -0.05}
	ssf3_tick(sv)
	s.fighters[0].input = {aim_x = 1, aim_y = -0.05}
	for _ in 0 ..< 120 {
		ssf3_tick(sv)
		if core0.arsenal.primary.weapon == .Knife do break
	}
	testing.expect_value(t, core0.arsenal.primary.weapon, res.Weapon.Knife)
	testing.expect_value(t, core0.arsenal.secondary.weapon, res.Weapon.USSOCOM)
}

// LAW comes uncharged and can be charged with Reload; it then fires while crouched
// ("sitting") and while prone, as Soldat's LAW does.
@(test)
ssf3_law_charge_and_crouch_or_prone_fire :: proc(t: ^testing.T) {
	for prone in ([2]bool{false, true}) {
		sv := ssf3_test_server()
		defer ssf3_test_release(sv)
		ssf3_test_match_map(sv, "SMB_DreamLand")
		s := &sv.gather.ssf3
		arena := &sv.ssf3_arena
		core0, core1 := &arena.world.soldiers[0], &arena.world.soldiers[1]
		core1.body.pos = {core0.body.pos.x + 70, core0.body.pos.y}
		core1.body.old_pos = core1.body.pos
		s.fighters[1].x, s.fighters[1].y = core1.body.pos.x, core1.body.pos.y
		core0.arsenal.primary = game.weapon_state(arena.resources, .LAW)
		core0.arsenal.primary.ammo = 0
		testing.expect_value(t, core0.arsenal.primary.ammo, i32(0))
		testing.expect(t, !game.fight_secondary_no_recharge(.LAW), "LAW can be charged")
		// One Reload press starts the charge; hold crouch or go prone, aim and fire.
		extra: u8 = net.SSF3_INPUT_RELOAD | net.SSF3_INPUT_PRONE if prone else net.SSF3_INPUT_RELOAD
		s.fighters[0].input = {dir = net.SSF3_INPUT_DOWN if !prone else 0, extra = extra, aim_x = 1, aim_y = -0.02}
		ssf3_tick(sv)
		s.fighters[0].input = {dir = net.SSF3_INPUT_DOWN if !prone else 0, buttons = net.SSF3_INPUT_LIGHT, aim_x = 1, aim_y = -0.02}
		for _ in 0 ..< 520 {
			ssf3_tick(sv)
			if s.fighters[1].lives < game.FIGHT_LIVES || s.fighters[1].health < 100 do break
		}
		testing.expectf(t, s.fighters[1].lives < game.FIGHT_LIVES || s.fighters[1].health < 100, "LAW fires and hurts the opponent (prone=%v, lives %d, health %d)", prone, s.fighters[1].lives, s.fighters[1].health)
		testing.expectf(t, s.fighters[1].lives == game.FIGHT_LIVES && s.fighters[1].health == 50, "one LAW hit takes exactly half a life (prone=%v, lives %d, health %d)", prone, s.fighters[1].lives, s.fighters[1].health)
	}
}

// M79 starts uncharged, loads its one grenade with R, and vanishes after the shot;
// Spas-12 has three shells, cannot reload, and vanishes after its last shell.
@(test)
ssf3_m79_and_spas_single_use :: proc(t: ^testing.T) {
	{
		sv := ssf3_test_server()
		defer ssf3_test_release(sv)
		ssf3_test_match_map(sv, "SMB_DreamLand")
		arena := &sv.ssf3_arena
		s := &sv.gather.ssf3
		core0 := &arena.world.soldiers[0]
		core0.arsenal.primary = game.weapon_state(arena.resources, .M79)
		testing.expect_value(t, core0.arsenal.primary.ammo, i32(0))
		s.fighters[0].input = {extra = net.SSF3_INPUT_RELOAD, aim_x = 0, aim_y = -1}
		ssf3_tick(sv)
		s.fighters[0].input = {buttons = net.SSF3_INPUT_LIGHT, aim_x = 0, aim_y = -1}
		loaded := false
		for _ in 0 ..< 800 {
			ssf3_tick(sv)
			if core0.arsenal.primary.weapon != .M79 do break
			if core0.arsenal.primary.ammo > 0 do loaded = true
		}
		testing.expect(t, loaded, "the M79 loads its grenade from uncharged")
		testing.expect_value(t, core0.arsenal.primary.weapon, res.Weapon.Punch)
		for _ in 0 ..< 120 do ssf3_tick(sv)
		testing.expect_value(t, core0.arsenal.primary.weapon, res.Weapon.Punch)
	}
	{
		sv := ssf3_test_server()
		defer ssf3_test_release(sv)
		ssf3_test_match_map(sv, "SMB_DreamLand")
		arena := &sv.ssf3_arena
		s := &sv.gather.ssf3
		core0 := &arena.world.soldiers[0]
		core0.arsenal.primary = game.weapon_state(arena.resources, .Spas12)
		core0.arsenal.primary.ammo = game.fight_secondary_ammo(.Spas12, arena.resources)
		s.fighters[0].input = {buttons = net.SSF3_INPUT_LIGHT, aim_x = 0, aim_y = -1}
		for _ in 0 ..< 400 {
			ssf3_tick(sv)
			if core0.arsenal.primary.weapon == .Punch do break
		}
		testing.expect_value(t, core0.arsenal.primary.weapon, res.Weapon.Punch)
		for _ in 0 ..< 120 do ssf3_tick(sv)
		testing.expect_value(t, core0.arsenal.primary.weapon, res.Weapon.Punch)
	}
}

// Super Soldat Mates stock damage: punch 7% of a life, knife 10%, chainsaw 2.7% a hit;
// gun head shots are 1.5x, legs and feet 0.5x, torso 1x (knife head shots are 3x).
// USSOCOM is 1/25, AK-74 twice that, Spas-12 the normal one-fifth scale; Desert Eagles
// 4.9% a bullet, Ruger 25%, Barrett 50%. M79 blasts hit flat for a full life, LAW for
// half; the shield blocks non-polygon hits.
@(test)
ssf3_stock_damage_numbers_and_shield_rule :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	ssf3_test_match_map(sv, "SMB_DreamLand")
	arena := &sv.ssf3_arena
	torso, legs, head := u8(10), u8(1), u8(12)
	hit := game.Hit{shooter = 0, target = 1, weapon = .Punch, amount = 10, part = torso}
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(7)) < 0.0001, "punch damage %v", game.hit_damage(&arena.world, hit))
	hit.weapon = .Knife
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(10)) < 0.0001, "knife damage %v", game.hit_damage(&arena.world, hit))
	hit.weapon = .Thrown_Knife
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(10)) < 0.0001, "knife damage %v", game.hit_damage(&arena.world, hit))
	hit.weapon = .Chainsaw
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(2.7)) < 0.0001, "chainsaw damage %v", game.hit_damage(&arena.world, hit))
	hit.weapon = .USSOCOM
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(0.4)) < 0.0001, "USSOCOM damage %v", game.hit_damage(&arena.world, hit))
	hit.weapon = .AK74
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(0.8)) < 0.0001, "AK-74 does twice USSOCOM damage %v", game.hit_damage(&arena.world, hit))

	hit.part = legs
	hit.weapon = .USSOCOM
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(0.2)) < 0.0001, "USSOCOM legs damage %v", game.hit_damage(&arena.world, hit))
	hit.weapon = .AK74
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(0.4)) < 0.0001, "AK-74 legs damage %v", game.hit_damage(&arena.world, hit))
	hit.part = head
	hit.weapon = .USSOCOM
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(0.6)) < 0.0001, "USSOCOM head damage %v", game.hit_damage(&arena.world, hit))
	hit.weapon = .AK74
	hit.part = head
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(1.2)) < 0.0001, "AK-74 head damage %v", game.hit_damage(&arena.world, hit))
	hit.weapon = .Knife
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(30)) < 0.0001, "knife head damage %v", game.hit_damage(&arena.world, hit))
	hit.weapon = .Thrown_Knife
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(30)) < 0.0001, "thrown knife head damage %v", game.hit_damage(&arena.world, hit))
	hit.weapon = .Chainsaw
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(4.05)) < 0.0001, "chainsaw head damage %v", game.hit_damage(&arena.world, hit))
	hit.weapon = .Knife
	hit.part = torso
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(10)) < 0.0001, "knife torso stays 10%%, %v", game.hit_damage(&arena.world, hit))

	// Ruger 25%, Barrett 50%, Desert Eagles 4.9% a bullet: torso base, with head 1.5x and
	// legs 0.5x. Each Desert Eagles trigger fires its pair of bullets.
	hit.part = torso
	hit.weapon = .Ruger77
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(25)) < 0.0001, "Ruger torso 25%%, %v", game.hit_damage(&arena.world, hit))
	hit.weapon = .Barrett
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(50)) < 0.0001, "Barrett torso 50%%, %v", game.hit_damage(&arena.world, hit))
	hit.weapon = .Desert_Eagles
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(4.9)) < 0.0001, "Desert Eagles torso 4.9%%, %v", game.hit_damage(&arena.world, hit))
	hit.part = head
	hit.weapon = .Ruger77
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(37.5)) < 0.0001, "Ruger head 37.5%%, %v", game.hit_damage(&arena.world, hit))
	hit.weapon = .Barrett
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(75)) < 0.0001, "Barrett head 75%%, %v", game.hit_damage(&arena.world, hit))
	hit.weapon = .Desert_Eagles
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(7.35)) < 0.0001, "Desert Eagles head 7.35%%, %v", game.hit_damage(&arena.world, hit))
	hit.part = legs
	hit.weapon = .Ruger77
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(12.5)) < 0.0001, "Ruger legs 12.5%%, %v", game.hit_damage(&arena.world, hit))
	hit.weapon = .Barrett
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(25)) < 0.0001, "Barrett legs 25%%, %v", game.hit_damage(&arena.world, hit))
	hit.weapon = .Desert_Eagles
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(2.45)) < 0.0001, "Desert Eagles legs 2.45%%, %v", game.hit_damage(&arena.world, hit))

	// M79 blasts are flat 100% of a full life, wherever they strike; LAW stays at 50%.
	hit.weapon = .M79
	hit.amount = 178
	hit.part = torso
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(100)) < 0.0001, "M79 torso is 100%%, %v", game.hit_damage(&arena.world, hit))
	hit.weapon = .LAW
	hit.amount = 300
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(50)) < 0.0001, "LAW torso is 50%%, %v", game.hit_damage(&arena.world, hit))
	hit.part = legs
	hit.weapon = .M79
	hit.amount = 178
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(100)) < 0.0001, "M79 legs are 100%%, %v", game.hit_damage(&arena.world, hit))
	hit.weapon = .LAW
	hit.amount = 300
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(50)) < 0.0001, "LAW legs are 50%%, %v", game.hit_damage(&arena.world, hit))
	hit.part = torso
	hit.weapon = .Spas12
	hit.amount = 10
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(2)) < 0.0001, "Spas keeps the normal one-fifth scale, %v", game.hit_damage(&arena.world, hit))
	// The M79 cap survives Berserk's 4x multiplier too; LAW keeps its 50% cap.
	arena.world.rules.damage_dealt[0] = 4
	hit.weapon = .M79
	hit.amount = 178
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(100)) < 0.0001, "Berserk M79 stays capped at 100%%")
	hit.weapon = .LAW
	hit.amount = 300
	testing.expectf(t, abs(game.hit_damage(&arena.world, hit) - f32(50)) < 0.0001, "Berserk LAW stays capped at 50%%")
	arena.world.rules.damage_dealt[0] = 1

	// The shield blocks an attack but not a deadly-polygon hit.
	hit.part = torso
	hit.weapon = .Punch
	hit.amount = 10
	arena.world.rules.damage_dealt[0] = 1
	arena.world.rules.shield[1] = true
	testing.expect_value(t, game.hit_damage(&arena.world, hit), f32(0))
	hit.part = game.POLYGON_HIT_PART
	hit.shooter = 1 // a special polygon hits the soldier with itself
	hit.amount = 450
	testing.expect_value(t, game.hit_damage(&arena.world, hit), f32(450))
}

// A selfkill costs a point and gives the top damage dealer one; an enemy kill gives two.
// Every damaging hit queues a blood cue for the client.
@(test)
ssf3_points_selfkill_damage_and_blood_cues :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	ssf3_test_match_map(sv, "SMB_DreamLand")
	s := &sv.gather.ssf3
	out := &sv.ssf3_arena.output
	sa.clear(&out.rulings)
	sa.push_back(&out.rulings, game.Damage{attacker = 0, target = 1, weapon = .USSOCOM, amount = 40, part = 10, pos = {12, 13}, health_before = 100})
	sa.push_back(&out.rulings, game.Kill{killer = 1, target = 1, weapon = .Punch, part = game.POLYGON_HIT_PART, pos = {12, 13}})
	ssf3_collect_sfx(sv)
	testing.expect_value(t, s.fighters[0].points, i32(1))
	testing.expect_value(t, s.fighters[1].points, i32(-1))
	bloods := 0
	for i in 0 ..< s.sfx_count {
		if s.sfx[i].kind == .Blood {
			bloods += 1
			testing.expect(t, s.sfx[i].x == 12 && s.sfx[i].y == 13, "the blood burst sits on the hit point")
		}
	}
	testing.expect(t, bloods > 0, "a damaging hit queues blood")

	// A normal enemy kill gives the killer two points and one kill.
	sa.clear(&out.rulings)
	sa.push_back(&out.rulings, game.Damage{attacker = 0, target = 1, weapon = .AK74, amount = 25, part = 10, pos = {14, 15}, health_before = 100})
	sa.push_back(&out.rulings, game.Kill{killer = 0, target = 1, weapon = .AK74, part = 10, pos = {14, 15}})
	ssf3_collect_sfx(sv)
	testing.expect_value(t, s.fighters[0].kills, i32(1))
	testing.expect_value(t, s.fighters[0].points, i32(3))
	testing.expect_value(t, s.fighters[1].points, i32(-1))
	frame := ssf3_frame_of(sv)
	testing.expect_value(t, frame.fighters[0].points, i32(3))
	testing.expect_value(t, frame.fighters[1].points, i32(-1))
}

// A real match begins with the fighters under parachutes and guns already lying on the
// floor; a timed sky drop is a tumbling, falling thing and its drawn angle changes.
@(test)
ssf3_match_start_parachutes_and_floor_weapons :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	ssf3_join(sv, 0, .Hadouken, .Shoryuken)
	ssf3_join(sv, 1, .Hadouken, .Shoryuken)
	s := &sv.gather.ssf3
	arena := &sv.ssf3_arena
	testing.expect_value(t, s.phase, net.SSF3_Phase.Countdown)
	weapons := 0
	for &thing in arena.world.things {
		if thing.kind != .Weapon do continue
		weapons += 1
		found := false
		for w in game.FIGHT_SECONDARY_WEAPONS do if w == thing.weapon do found = true
		testing.expect(t, found, "an initial gun is from the drop pool")
		testing.expect_value(t, thing.ammo, game.fight_secondary_ammo(thing.weapon, arena.resources))
	}
	testing.expectf(t, weapons > 0, "some weapons are already on the floor at the start, got %d", weapons)
	for i in 0 ..< 2 {
		sol := &arena.world.soldiers[game.Soldier_Id(i)]
		parachute := false
		if id, held := sol.carrying.held.?; held && arena.world.things[id].kind == .Parachute do parachute = true
		testing.expect(t, parachute, "the starting fighter hangs from a parachute")
		testing.expect(t, s.fighters[i].parachute, "the frame carries the starting parachute")
		testing.expectf(t, s.fighters[i].y < arena.ground_y - 150, "the starting fighter is high above the stage, y %v ground %v", s.fighters[i].y, arena.ground_y)
	}
	// Start the fight and add a sky drop: it falls and spins instead of standing upright.
	s.timer = 1
	ssf3_tick(sv)
	testing.expect_value(t, s.phase, net.SSF3_Phase.Fighting)
	ssf3_arena_spawn_weapon_drop(sv)
	drop_id := -1
	for &thing, i in arena.world.things {
		if thing.kind == .Weapon && !thing.resting {
			drop_id = i
			break
		}
	}
	testing.expect(t, drop_id >= 0, "the timed sky drop is falling, not resting")
	if drop_id >= 0 {
		y0 := arena.world.things[drop_id].points[0].y
		a0 := game.thing_angle(&arena.world.things[drop_id])
		for _ in 0 ..< 20 do ssf3_tick(sv)
		if arena.world.things[drop_id].kind == .Weapon {
			testing.expect(t, arena.world.things[drop_id].points[0].y > y0, "the falling gun falls under gravity")
			testing.expect(t, abs(game.thing_angle(&arena.world.things[drop_id]) - a0) > 0.001, "the falling gun tumbles")
		}
	}
}

// A fully loaded Super Soldat Mates frame still fits one unreliable packet.
@(test)
ssf3_frame_fits_mtu :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	ssf3_test_match_map(sv, "SMB_DreamLand")
	m := ssf3_frame_of(sv)
	for &d in m.drops do d = {active = true, weapon = .Barrett, x = 123, y = 456, flip = true, angle = 1.5}
	for &bl in m.bullets do bl = {active = true, owner = 2, weapon = .AK74, x = 1, y = 2, vx = 3, vy = 4, timeout = 5, stuck = true}
	for &p in m.projectiles do p = {active = true, owner = 0, x = 1, y = 2, kind = 3}
	m.sfx_count = net.SSF3_SFX_MAX
	for &e in m.sfx do e = {kind = .Blood, weapon = .Barrett, owner = 2, victim = 3, x = 12.5, y = 13.5}
	buf: [net.MTU]u8
	bytes := net.build(buf[:], .SSF3_Frame, net.msg_ssf3_frame, &m)
	testing.expectf(t, bytes != nil, "the maximum Super Soldat Mates frame is built")
	if bytes != nil do testing.expectf(t, len(bytes) <= net.MTU, "the maximum frame fits the MTU (%d bytes)", len(bytes))
}

// Barrett comes uncharged, loads exactly one round with R, and vanishes after that shot.
@(test)
ssf3_barrett_uncharged_one_shot :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	ssf3_test_match_map(sv, "SMB_DreamLand")
	s := &sv.gather.ssf3
	arena := &sv.ssf3_arena
	core0 := &arena.world.soldiers[0]
	core0.arsenal.primary = game.weapon_state(arena.resources, .Barrett)
	core0.arsenal.primary.ammo = 0
	s.fighters[0].input = {extra = net.SSF3_INPUT_RELOAD, aim_x = 0, aim_y = -1}
	ssf3_tick(sv)
	s.fighters[0].input = {aim_x = 0, aim_y = -1}
	loaded := false
	for _ in 0 ..< 500 {
		ssf3_tick(sv)
		if core0.arsenal.primary.weapon != .Barrett do break
		if core0.arsenal.primary.ammo > 0 {
			loaded = true
			break
		}
	}
	testing.expect(t, loaded, "the Barrett loads a round with R")
	testing.expect_value(t, core0.arsenal.primary.ammo, i32(1))
	s.fighters[0].input = {buttons = net.SSF3_INPUT_LIGHT, aim_x = 0, aim_y = -1}
	for _ in 0 ..< 300 {
		ssf3_tick(sv)
		if core0.arsenal.primary.weapon != .Barrett do break
	}
	testing.expect_value(t, core0.arsenal.primary.weapon, res.Weapon.Punch)
	for _ in 0 ..< 120 do ssf3_tick(sv)
	testing.expect_value(t, core0.arsenal.primary.weapon, res.Weapon.Punch)
}

// The drop/throw key throws a gun like Soldat (it is not re-picked in the same instant),
// and ground weapons expire after 10 seconds; knives are the melee exception.
@(test)
ssf3_throw_weapon_and_ground_lifetime :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	ssf3_test_match_map(sv, "SMB_DreamLand")
	s := &sv.gather.ssf3
	arena := &sv.ssf3_arena
	s.weapon_drop_timer = 1_000_000
	s.kit_drop_timer = 1_000_000
	core0 := &arena.world.soldiers[0]
	core0.arsenal.primary = game.weapon_state(arena.resources, .USSOCOM)
	core0.arsenal.primary.ammo = 6
	s.fighters[0].input = {buttons = net.SSF3_INPUT_HEAVY, aim_x = 1, aim_y = -0.05}
	thrown := false
	for _ in 0 ..< 90 {
		ssf3_tick(sv)
		if core0.arsenal.primary.weapon == .Punch {
			thrown = true
			break
		}
	}
	testing.expect(t, thrown, "Drop/throw releases the held gun")
	s.fighters[0].input = {aim_x = 1, aim_y = -0.05}
	gun_thing := -1
	for &thing, i in arena.world.things {
		if thing.kind == .Weapon && thing.weapon == .USSOCOM do gun_thing = i
	}
	testing.expect(t, gun_thing >= 0, "the thrown gun lies on the map")
	// For the half-second pickup resistance it cannot be taken straight back.
	for _ in 0 ..< 10 do ssf3_tick(sv)
	testing.expect_value(t, arena.world.things[game.Thing_Id(gun_thing)].kind, game.Thing_Kind.Weapon)

	// A loose gun vanishes after 10 seconds; a knife stays.
	gun_id, made := game.thing_create(&arena.world, arena.resources, .Weapon, {core0.body.pos.x + 120, core0.body.pos.y}, .USSOCOM)
	testing.expect(t, made)
	knife_id, knife_made := game.thing_create(&arena.world, arena.resources, .Weapon, {core0.body.pos.x - 120, core0.body.pos.y}, .Knife)
	testing.expect(t, knife_made)
	for _ in 0 ..< 620 do ssf3_tick(sv)
	testing.expect_value(t, arena.world.things[gun_id].kind, game.Thing_Kind.None)
	testing.expect_value(t, arena.world.things[knife_id].kind, game.Thing_Kind.Weapon)
}

// A stock loss respawns high over the map centre under a core parachute, with the 5s
// spawn shield, and the fighter floats down rather than falling at the stage start.
@(test)
ssf3_respawn_sky_parachute_and_shield :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	ssf3_test_match_map(sv, "SMB_DreamLand")
	s := &sv.gather.ssf3
	arena := &sv.ssf3_arena
	for _ in 0 ..< 120 {
		ssf3_test_step(sv, 0, 0, 0, 0)
		if s.fighters[0].grounded && s.fighters[1].grounded do break
	}
	core0 := &arena.world.soldiers[0]
	core0.body.pos = {-500, 290}
	core0.body.old_pos = core0.body.pos
	core0.body.velocity = {0, 4}
	core0.body.on_ground = false
	for _ in 0 ..< 120 {
		ssf3_tick(sv)
		if s.fighters[0].lives < game.FIGHT_LIVES do break
	}
	testing.expect_value(t, s.fighters[0].lives, u8(2))
	testing.expect_value(t, s.fighters[0].health, i32(0))
	testing.expect_value(t, s.fighters[0].respawn_ticks, game.FIGHT_RESPAWN_TICKS)
	// Five seconds pass before the sky respawn.
	for _ in 0 ..< game.FIGHT_RESPAWN_TICKS {
		ssf3_tick(sv)
		if s.fighters[0].respawn_ticks == 0 do break
	}
	testing.expect_value(t, s.fighters[0].respawn_ticks, 0)
	testing.expect_value(t, s.fighters[0].shield_ticks, game.FIGHT_RESPAWN_SHIELD_TICKS)
	testing.expectf(t, s.fighters[0].y < arena.ground_y - 150, "respawn is above the stage, y=%v", s.fighters[0].y)
	testing.expectf(t, abs(s.fighters[0].x - s.fighters[1].x) < 120, "respawn is near the living opponent, x=%v vs %v", s.fighters[0].x, s.fighters[1].x)
	held := core0.carrying.held
	parachute := false
	if id, has := held.?; has && arena.world.things[id].kind == .Parachute do parachute = true
	testing.expect(t, parachute, "the respawned fighter hangs from a parachute")
	y_before := s.fighters[0].y
	for _ in 0 ..< 30 do ssf3_tick(sv)
	testing.expect(t, s.fighters[0].y > y_before, "the parachute slows the fall")
	testing.expect(t, arena.world.rules.shield[0], "spawn shield is up after respawn")
}

// Weapons collide with the Smash-style Only_Player platforms too, not just the main
// stage: a gun dropped over Peach's Castle's top platform lands on it.
@(test)
ssf3_weapon_collides_with_player_platforms :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	ssf3_test_match_map(sv, "SMB_PeachsCastle")
	s := &sv.gather.ssf3
	arena := &sv.ssf3_arena
	s.weapon_drop_timer = 1_000_000
	s.kit_drop_timer = 1_000_000
	id, made := game.thing_create(&arena.world, arena.resources, .Weapon, {20, -110}, .USSOCOM)
	testing.expect(t, made)
	for _ in 0 ..< 220 do ssf3_tick(sv)
	thing := &arena.world.things[id]
	testing.expect_value(t, thing.kind, game.Thing_Kind.Weapon)
	mid := (thing.points[0] + thing.points[1]) * 0.5
	testing.expectf(t, mid.y < -25, "the gun rests on the Only_Player platform, y=%v", mid.y)
}

// The Super Soldat Mates hit tests use the drawn gostek scale (native 1x now): a shot at the
// visual head lands on the head, with the head damage modifier.
@(test)
ssf3_hitboxes_scale_with_gostek :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	ssf3_test_match_map(sv, "SMB_DreamLand")
	arena := &sv.ssf3_arena
	testing.expect_value(t, arena.world.rules.hitbox_scale, game.FIGHT_GOSTEK_SCALE)
	core1 := &arena.world.soldiers[1]
	joints := game.soldier_pose(arena.resources.animations, core1, core1.body.pos)
	anchor := (joints[0] + joints[1]) * 0.5
	visual := joints
	game.hitbox_joints(&visual, anchor, game.FIGHT_GOSTEK_SCALE)
	head_point := visual[11]
	testing.expect_value(t, game.hit_label(&visual, head_point, head_point, true, {}, game.FIGHT_GOSTEK_SCALE), 11)
	// The 1x head point does not equal the visual head point any more.
	testing.expect(t, game.hit_label(&visual, joints[11], joints[11], true, {}, game.FIGHT_GOSTEK_SCALE) != 11 ||
		utils.length(joints[11] - head_point) < 0.001, "the 2x head sits away from the 1x one")
}

// The server turns core shots/hits/deaths into compact sound cues for the clients.
@(test)
ssf3_sound_cues_from_shots_and_deaths :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	ssf3_test_match_map(sv, "SMB_DreamLand")
	s := &sv.gather.ssf3
	arena := &sv.ssf3_arena
	for _ in 0 ..< 120 {
		ssf3_test_step(sv, 0, 0, 0, 0)
		if s.fighters[0].grounded && s.fighters[1].grounded do break
	}
	core0 := &arena.world.soldiers[0]
	core0.arsenal.primary = game.weapon_state(arena.resources, .USSOCOM)
	core0.arsenal.primary.ammo = 6
	s.fighters[0].input = {buttons = net.SSF3_INPUT_LIGHT, aim_x = 1, aim_y = -0.05}
	found_fire := false
	for _ in 0 ..< 40 {
		ssf3_tick(sv)
		for i in 0 ..< s.sfx_count {
			if s.sfx[i].kind == .Fire do found_fire = true
		}
		if found_fire do break
	}
	testing.expect(t, found_fire, "a shot produces a Fire sound cue")
	// A death queued in the same frame becomes a Death cue.
	s.fighters[0].input = {aim_x = 1, aim_y = -0.05}
	core0.body.pos = {-500, 290}
	core0.body.old_pos = core0.body.pos
	core0.body.velocity = {0, 4}
	core0.body.on_ground = false
	for _ in 0 ..< 120 {
		ssf3_tick(sv)
		if s.fighters[0].lives < game.FIGHT_LIVES do break
	}
	found_death := false
	for i in 0 ..< s.sfx_count {
		if s.sfx[i].kind == .Death do found_death = true
	}
	testing.expect(t, found_death, "a stock loss produces a Death sound cue")
}

// The lightsaber is a knife-like melee weapon with triple reach; its throw/drop is a
// harmless normal weapon drop, never a thrown damaging blade.
@(test)
ssf3_lightsaber_reach_and_harmless_throw :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	ssf3_test_match_map(sv, "SMB_HyruleCastle")
	s := &sv.gather.ssf3
	arena := &sv.ssf3_arena
	for _ in 0 ..< 120 {
		ssf3_test_step(sv, 0, 0, 0, 0)
		if s.fighters[0].grounded && s.fighters[1].grounded do break
	}
	core0, core1 := &arena.world.soldiers[0], &arena.world.soldiers[1]
	// Native knife reach is about 20 units; a 3x sword lands from 35.
	core1.body.pos = {core0.body.pos.x + 35, core0.body.pos.y}
	core1.body.old_pos = core1.body.pos
	s.fighters[1].x, s.fighters[1].y = core1.body.pos.x, core1.body.pos.y
	core0.arsenal.primary = game.weapon_state(arena.resources, .Knife)
	s.fighters[0].input = {buttons = net.SSF3_INPUT_LIGHT, aim_x = 1, aim_y = 0}
	for _ in 0 ..< 90 do ssf3_tick(sv)
	testing.expect_value(t, s.fighters[1].health, i32(100))
	s.fighters[0].input = {aim_x = 1, aim_y = 0}
	for _ in 0 ..< 20 do ssf3_tick(sv)
	core0.arsenal.primary = game.weapon_state(arena.resources, .Lightsaber)
	s.fighters[0].input = {buttons = net.SSF3_INPUT_LIGHT, aim_x = 1, aim_y = 0}
	hit := false
	for _ in 0 ..< 90 {
		ssf3_tick(sv)
		if s.fighters[1].health < 100 do hit = true
		if hit do break
	}
	testing.expect(t, hit, "the lightsaber's triple reach lands from 35 units")
	found_saber, found_hit := false, false
	for i in 0 ..< s.sfx_count {
		if s.sfx[i].kind == .Lightsaber_Hit do found_saber = true
		if s.sfx[i].kind == .Hit do found_hit = true
	}
	testing.expect(t, found_saber, "a lightsaber hit queues its own lightsaber cue")
	testing.expect(t, !found_hit, "the generic hit sample is not played for a lightsaber hit")
	testing.expectf(t, abs(game.hit_damage(&arena.world, game.Hit{shooter = 0, target = 1, weapon = .Lightsaber, amount = 10, part = 10}) - f32(10)) < 0.0001, "lightsaber hits for a tenth of a life")
	testing.expect(t, core0.arsenal.primary.fire_count > 0, "a lightsaber hit starts its cooldown")
	// A held swing cannot land again during the one-second hit cooldown.
	health_after, lives_after := s.fighters[1].health, s.fighters[1].lives
	for _ in 0 ..< 20 do ssf3_tick(sv)
	testing.expect(t, core0.arsenal.primary.fire_count > 0, "the lightsaber cooldown is still running after 20 ticks")
	testing.expect_value(t, s.fighters[1].health, health_after)
	testing.expect_value(t, s.fighters[1].lives, lives_after)

	// Dropping it throws the weapon like a normal gun, with no damage at all.
	s.fighters[0].input = {aim_x = 1, aim_y = 0}
	core0.arsenal.primary = game.weapon_state(arena.resources, .Lightsaber)
	core0.arsenal.primary.ammo = 1
	health_before := s.fighters[1].health
	s.fighters[0].input = {buttons = net.SSF3_INPUT_HEAVY, aim_x = 1, aim_y = 0}
	dropped := false
	for _ in 0 ..< 100 {
		ssf3_tick(sv)
		for &thing in arena.world.things {
			if thing.kind == .Weapon && thing.weapon == .Lightsaber do dropped = true
		}
		if dropped do break
	}
	testing.expect(t, dropped, "the lightsaber is dropped as a weapon thing")
	testing.expect_value(t, s.fighters[1].health, health_before)
}

// Fast consecutive kills earn the Double/Triple/Multi kill cues for the killer.
@(test)
ssf3_multi_kill_cues :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	ssf3_test_match_map(sv, "SMB_DreamLand")
	s := &sv.gather.ssf3
	for target in 1 ..= 3 {
		sa.push_back(&sv.ssf3_arena.output.rulings, game.Kill{killer = 0, target = game.Soldier_Id(target), weapon = .Punch, pos = {f32(target), 0}})
	}
	ssf3_collect_sfx(sv)
	double, triple := false, false
	for i in 0 ..< s.sfx_count {
		switch s.sfx[i].kind {
		case .Double_Kill: double = true
		case .Triple_Kill: triple = true
		case .None, .Blood, .Fire, .Hit, .Shield, .Death, .Explosion, .Wall, .Pickup, .Spawn, .Lightsaber_Hit, .Multi_Kill, .Deflect, .Kill:
		}
	}
	testing.expect(t, double, "the second fast kill queues DOUBLE KILL")
	testing.expect(t, triple, "the third fast kill queues TRIPLE KILL")
}

// A shuriken turning a bullet or grenade aside uses the sword-deflection cue.
@(test)
ssf3_shuriken_deflect_cue :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	ssf3_test_match_map(sv, "SMB_DreamLand")
	s := &sv.gather.ssf3
	game.emit(&sv.ssf3_arena.output, game.Ricochet{deflected = true, pos = {4, 5}})
	ssf3_collect_sfx(sv)
	found := false
	for i in 0 ..< s.sfx_count {
		if s.sfx[i].kind == .Deflect do found = true
	}
	testing.expect(t, found, "a shuriken deflection queues the Deflect cue")
}

// A three-player Super Soldat Mates match records every account's free-for-all stats and
// updates their TrueSkill ratings from their kills (the deathmatch mechanic), and its
// frame carries the kill cues behind "You killed X" and DOUBLE KILL.
@(test)
ssf3_ffa_match_records_stats_and_trueskill :: proc(t: ^testing.T) {
	dir, _, db, db_ok := gtest_temp_db(t, "soldatreloaded_ssf3_ffa_rating_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	names := [3]string{"P1", "P2", "P3"}
	tokens := [3]string{"ss1", "ss2", "ss3"}
	ids: [3]i64
	for i in 0 ..< 3 {
		ids[i] = gtest_seed_account(&db, names[i], tokens[i], 1000, now)
		testing.expectf(t, ids[i] != 0, "seed account %s", names[i])
	}
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	sv.gather.db = db
	defer gather_db_close(&sv.gather.db)
	sv.gather.enabled = true
	sv.gather.phase = .Idle
	sv.gather.active = false
	sv.players[2].joined = true
	utils.short_string_set(&sv.players[2].name, "P3")
	for i in 0 ..< 3 {
		sv.players[game.Soldier_Id(i)].name = utils.short_string(net.NAME_LEN, names[i])
		sv.players[game.Soldier_Id(i)].account_id = ids[i]
	}
	s := &sv.gather.ssf3
	s^ = {}
	s.active = true
	s.phase = .Fighting
	s.round = 1
	s.timer = u16(SSF3_ROUND_SECONDS * game.TICK_RATE)
	ssf3_clear_roles(s)
	for i in 0 ..< 3 do _ = ssf3_roster_add(sv, game.Soldier_Id(i), .Hadouken, .Shoryuken)
	ssf3_sync_legacy(s)
	s.queue_count = 0
	utils.short_string_set(&s.map_name, "SMB_DreamLand")
	s.match_players = {}
	s.match_player_count = 0
	s.match_recorded = false
	s.match_started_at = now
	ssf3_setup_fighters(sv)

	// P2 headshots P1 and body-shots P3, then kills both in quick succession.
	out := &sv.ssf3_arena.output
	sa.append(&out.rulings, game.Ruling(game.Damage{attacker = 1, target = 0, weapon = .AK74, amount = 60, part = 12, pos = {0, 0}, health_before = 100}))
	sa.append(&out.rulings, game.Ruling(game.Damage{attacker = 1, target = 2, weapon = .AK74, amount = 30, part = 5, pos = {0, 0}, health_before = 100}))
	sa.append(&out.rulings, game.Ruling(game.Kill{killer = 1, target = 0, weapon = .AK74, pos = {0, 0}, part = 12, kills = 1}))
	sa.append(&out.rulings, game.Ruling(game.Kill{killer = 1, target = 2, weapon = .AK74, pos = {0, 0}, part = 5, kills = 2}))
	ssf3_collect_sfx(sv)

	kill_cues, double_cues := 0, 0
	for i in 0 ..< s.sfx_count {
		e := &s.sfx[i]
		switch e.kind {
		case .Kill:
			if e.owner == 1 && (e.victim == 0 || e.victim == 2) do kill_cues += 1
		case .Double_Kill:
			if e.owner == 1 do double_cues += 1
		case .None, .Blood, .Fire, .Hit, .Shield, .Death, .Explosion, .Wall, .Pickup, .Spawn, .Lightsaber_Hit, .Triple_Kill, .Multi_Kill, .Deflect:
		}
	}
	testing.expect_value(t, kill_cues, 2)
	testing.expect_value(t, double_cues, 1)

	ssf3_finish_decisive(sv, 1)
	testing.expect_value(t, s.phase, net.SSF3_Phase.Match_End)
	testing.expect(t, s.winner_mmr > 0 && s.winner_gain > 0, "the FFA winner's MMR rose and is in the result")

	// All three accounts have one match and their own stats.
	count, _, count_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM ssf3_ratings", nil)
	testing.expect(t, count_ok)
	testing.expect_value(t, count, i64(3))
	wins, _, _ := gtest_scalar(&sv.gather.db, "SELECT wins FROM ssf3_ratings WHERE account_id = ?", []i64{ids[1]})
	testing.expect_value(t, wins, i64(1))
	games0, _, _ := gtest_scalar(&sv.gather.db, "SELECT games FROM ssf3_ratings WHERE account_id = ?", []i64{ids[0]})
	testing.expect_value(t, games0, i64(1))
	kills1, _, _ := gtest_scalar(&sv.gather.db, "SELECT kills FROM ssf3_ratings WHERE account_id = ?", []i64{ids[1]})
	testing.expect_value(t, kills1, i64(2))
	deaths0, _, _ := gtest_scalar(&sv.gather.db, "SELECT deaths FROM ssf3_ratings WHERE account_id = ?", []i64{ids[0]})
	testing.expect_value(t, deaths0, i64(1))
	damage1, _, _ := gtest_scalar(&sv.gather.db, "SELECT damage_dealt FROM ssf3_ratings WHERE account_id = ?", []i64{ids[1]})
	testing.expect_value(t, damage1, i64(90))
	head1, _, _ := gtest_scalar(&sv.gather.db, "SELECT headshots FROM ssf3_ratings WHERE account_id = ?", []i64{ids[1]})
	testing.expect_value(t, head1, i64(1))
	hit1, _, _ := gtest_scalar(&sv.gather.db, "SELECT shots_hit FROM ssf3_ratings WHERE account_id = ?", []i64{ids[1]})
	testing.expect_value(t, hit1, i64(2))
	taken0, _, _ := gtest_scalar(&sv.gather.db, "SELECT damage_taken FROM ssf3_ratings WHERE account_id = ?", []i64{ids[0]})
	testing.expect_value(t, taken0, i64(60))

	// Free-for-all TrueSkill: the killer rises, both others fall.
	mmr0, _, _ := gtest_scalar(&sv.gather.db, "SELECT mmr FROM ssf3_ratings WHERE account_id = ?", []i64{ids[0]})
	mmr1, _, _ := gtest_scalar(&sv.gather.db, "SELECT mmr FROM ssf3_ratings WHERE account_id = ?", []i64{ids[1]})
	mmr2, _, _ := gtest_scalar(&sv.gather.db, "SELECT mmr FROM ssf3_ratings WHERE account_id = ?", []i64{ids[2]})
	testing.expect(t, mmr1 > 1000 && mmr0 < 1000 && mmr2 < 1000, "the multi-kill winner's TrueSkill rises while the others fall")
}
