package server

import "core:os"
import "core:testing"
import "core:time"

import "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"

// SSF3 tests: direct simulation of the fighting mechanics and real-socket tests of the
// lobby, queue, concurrent deathmatch, forfeits, ratings and the state/frame wire.
//
//   odin test apps/server -define:ODIN_TEST_THREADS=1

SSF3_TEST_PORT_1 :: 40052
SSF3_TEST_PORT_2 :: 40053
SSF3_TEST_PORT_3 :: 40056
SSF3_TEST_PORT_4 :: 40057
SSF3_TEST_PORT_5 :: 40058 // concurrent deathmatch + SSF3 round rotation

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
	sv.players[0].joined = true
	sv.players[1].joined = true
	utils.short_string_set(&sv.players[0].name, "P1")
	utils.short_string_set(&sv.players[1].name, "P2")
	return sv
}

// Put two fighters in a fresh Fighting round (0 = champion, 1 = challenger).
ssf3_test_match :: proc(sv: ^Server, f0, f1: net.SSF3_Fighter) {
	s := &sv.gather.ssf3
	s^ = {}
	s.active = true
	s.phase = .Waiting
	s.round = 1
	s.champion = net.SSF3_Player{slot = 0, fighter = f0, name = sv.players[0].name, primary_power = ssf3_primary_power_of(f0), secondary_power = ssf3_secondary_power_of(f0)}
	s.challenger = net.SSF3_Player{slot = 1, fighter = f1, name = sv.players[1].name, primary_power = ssf3_primary_power_of(f1), secondary_power = ssf3_secondary_power_of(f1)}
	ssf3_clear_result(s)
	ssf3_begin_match(sv)
	s.timer = 1
	ssf3_tick(sv) // Countdown -> Fighting
}

ssf3_test_step :: proc(sv: ^Server, dir0, btn0, dir1, btn1: u8, extra0: u8 = 0, extra1: u8 = 0) {
	s := &sv.gather.ssf3
	s.fighters[0].input = {dir = dir0, buttons = btn0, extra = extra0}
	s.fighters[1].input = {dir = dir1, buttons = btn1, extra = extra1}
	ssf3_tick(sv)
}

// An active, idle SSF3 lobby with one waiting champion and nothing else (no game/DM state
// needed for the direct practice tests).
ssf3_test_lobby :: proc(sv: ^Server, champion: game.Soldier_Id, fighter: net.SSF3_Fighter = .Ryu) {
	s := &sv.gather.ssf3
	s^ = {}
	s.active = true
	s.phase = .Waiting
	s.round = 1
	s.champion = net.SSF3_Player{slot = u8(champion), fighter = fighter, name = sv.players[champion].name, primary_power = ssf3_primary_power_of(fighter), secondary_power = ssf3_secondary_power_of(fighter)}
	s.challenger = ssf3_player_empty()
	for i in 0 ..< SSF3_QUEUE_MAX do s.queue[i] = ssf3_player_empty()
	ssf3_clear_result(s)
}

ssf3_test_ready_pair :: proc(s: ^SSF3) {
	s.fighters[0].x = 400.0
	s.fighters[1].x = 450.0
	for i in 0 ..< 2 {
		f := &s.fighters[i]
		f.vx = 0.0
		f.y = 0.0
		f.vy = 0.0
		f.grounded = true
		f.crouching = false
		f.jetting = false
		f.attack_dir = 0.0
		f.secondary_cd = 0
		f.health = SSF3_START_HEALTH
		f.state = .Idle
		f.attack = .None
		f.attack_frame = 0
		f.attack_hit = false
		f.attack_spawned = false
		f.hitstun = 0
		f.blockstun = 0
		f.blocking = false
		f.combo = 0
		f.input = {}
		f.prev_input = {}
		f.hist_len = 0
	}
	s.projectiles = {}
}

// ── Simulation tests ──────────────────────────────────────────────────────────────

// Movement, jump, crouch, a light hit, block (20% chip, blockstun, pushback), and a
// light -> heavy chain counting as a two-hit combo that resets when the hitstun ends.
@(test)
ssf3_sim_movement_block_attack_combo :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	ssf3_test_match(sv, .Ryu, .Ken)
	s := &sv.gather.ssf3
	testing.expect_value(t, s.phase, net.SSF3_Phase.Fighting)
	testing.expect_value(t, s.timer, u16(SSF3_ROUND_SECONDS * game.TICK_RATE))
	testing.expect_value(t, s.fighters[0].x, SSF3_START_X_0)
	testing.expect_value(t, s.fighters[1].x, SSF3_START_X_1)

	// Walking in either direction moves each fighter.
	for _ in 0 ..< 5 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, net.SSF3_INPUT_LEFT, 0)
	testing.expect(t, s.fighters[0].x > SSF3_START_X_0 && s.fighters[0].state == .Walk, "P1 walks right")
	testing.expect(t, s.fighters[1].x < SSF3_START_X_1 && s.fighters[1].state == .Walk, "P2 walks left")
	// Auto-facing: P1 faces right (toward P2), P2 faces left.
	testing.expect(t, !s.fighters[0].facing_left && s.fighters[1].facing_left, "fighters auto-face each other")

	// Jump: Soldat's jump has its wind-up frames before it leaves the ground; holding W
	// gives the full arc and gravity brings it back down.
	ssf3_test_step(sv, 0, 0, 0, 0)
	for _ in 0 ..< 12 do ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	testing.expect(t, s.fighters[0].y > 0.0 && !s.fighters[0].grounded, "jump leaves the ground")
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Jump)
	for _ in 0 ..< 220 {
		ssf3_test_step(sv, 0, 0, 0, 0)
		if s.fighters[0].grounded && s.fighters[0].state == .Idle && s.fighters[0].y <= 0.01 do break
	}
	testing.expect(t, s.fighters[0].grounded && s.fighters[0].y <= 0.01, "the jump lands")
	// A jump keeps horizontal momentum; let friction bring P1 to a stop before crouching
	// (a fresh S while still sliding would be a roll, tested separately).
	for _ in 0 ..< 30 {
		if abs(s.fighters[0].vx) == 0.0 do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect_value(t, s.fighters[0].vx, f32(0.0))

	// Crouch: holding down while standing still crouches and does not walk.
	ssf3_test_step(sv, 0, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Crouch)

	// Light attack: Ryu's light does 5, hitstuns, and counts as a one-hit combo.
	ssf3_test_step(sv, 0, 0, 0, 0)
	ssf3_test_ready_pair(s)
	ssf3_test_step(sv, 0, net.SSF3_INPUT_LIGHT, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Light)
	for _ in 0 ..< 12 {
		if s.fighters[1].health < 100 do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect_value(t, s.fighters[1].health, i32(95))
	testing.expect(t, s.fighters[1].hitstun > 0 && s.fighters[1].state == .Hit, "the light hit stuns")
	testing.expect(t, s.fighters[1].x > 450.0, "the hit pushes the target back")
	testing.expect_value(t, s.fighters[0].combo, u8(1))
	testing.expect_value(t, s.fighters[1].combo, u8(1))
	frame := ssf3_frame_of(sv)
	testing.expect_value(t, frame.fighters[1].health, u16(95))
	testing.expect(t, frame.fighters[1].hitstun > 0, "the frame carries hitstun")
	testing.expect_value(t, frame.fighters[0].combo, u8(1))

	// Block: holding block turns the same light into 20% chip (min 1), blockstun and
	// pushback, with no combo.
	for _ in 0 ..< 30 do ssf3_test_step(sv, 0, 0, 0, 0)
	ssf3_test_ready_pair(s)
	ssf3_test_step(sv, 0, net.SSF3_INPUT_LIGHT, 0, net.SSF3_INPUT_BLOCK)
	for _ in 0 ..< 12 {
		if s.fighters[1].health < 100 do break
		ssf3_test_step(sv, 0, 0, 0, net.SSF3_INPUT_BLOCK)
	}
	testing.expect_value(t, s.fighters[1].health, i32(99)) // 20% of 5, rounded, at least 1
	testing.expect(t, s.fighters[1].blockstun > 0 && s.fighters[1].state == .Block, "the block stuns")
	testing.expect(t, s.fighters[1].x > 450.0, "the block pushes back")
	testing.expect_value(t, s.fighters[0].combo, u8(0))
	testing.expect_value(t, s.fighters[1].combo, u8(0))

	// Light -> heavy chain: press heavy after the light's recovery; both hits land while
	// the target is in hitstun, so the combo counter reaches 2 and resets after hitstun.
	for _ in 0 ..< 30 do ssf3_test_step(sv, 0, 0, 0, 0)
	ssf3_test_ready_pair(s)
	ssf3_test_step(sv, 0, net.SSF3_INPUT_LIGHT, 0, 0)
	for _ in 0 ..< 12 {
		if s.fighters[1].hitstun > 0 do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect_value(t, s.fighters[0].combo, u8(1))
	for _ in 0 ..< 30 {
		if s.fighters[0].attack == .None do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	ssf3_test_step(sv, 0, net.SSF3_INPUT_HEAVY, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Heavy)
	for _ in 0 ..< 20 {
		if s.fighters[0].combo >= 2 do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect_value(t, s.fighters[0].combo, u8(2))
	testing.expect_value(t, s.fighters[1].combo, u8(2))
	testing.expect_value(t, s.fighters[1].health, i32(85))
	for _ in 0 ..< 60 {
		if s.fighters[1].hitstun == 0 do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect_value(t, s.fighters[0].combo, u8(0))
	testing.expect_value(t, s.fighters[1].combo, u8(0))
}

// Vertical hurtboxes: a crouching gostek ducks a standing punch and a high Hadouken; a
// low kick still connects with a croucher, but a jumping gostek clears the low kick.
@(test)
ssf3_sim_vertical_hurtboxes_and_kick :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	ssf3_test_match(sv, .Ryu, .Ken)
	s := &sv.gather.ssf3

	// Crouch under a light punch.
	ssf3_test_ready_pair(s)
	for _ in 0 ..< 8 do ssf3_test_step(sv, 0, 0, net.SSF3_INPUT_DOWN, 0)
	testing.expect_value(t, s.fighters[1].state, net.SSF3_Fighter_State.Crouch)
	ssf3_test_step(sv, 0, net.SSF3_INPUT_LIGHT, net.SSF3_INPUT_DOWN, 0)
	for _ in 0 ..< 16 do ssf3_test_step(sv, 0, 0, net.SSF3_INPUT_DOWN, 0)
	testing.expect_value(t, s.fighters[1].health, i32(100))

	// A crouching target still gets hit by the low foot kick.
	ssf3_test_ready_pair(s)
	for _ in 0 ..< 8 do ssf3_test_step(sv, 0, 0, net.SSF3_INPUT_DOWN, 0)
	ssf3_test_step(sv, 0, 0, net.SSF3_INPUT_DOWN, 0, extra0 = net.SSF3_INPUT_KICK)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Kick)
	for _ in 0 ..< 16 do ssf3_test_step(sv, 0, 0, net.SSF3_INPUT_DOWN, 0)
	testing.expect_value(t, s.fighters[1].health, i32(100) - ssf3_kick_damage(.Ryu))

	// A jump clears the low kick.
	ssf3_test_ready_pair(s)
	for _ in 0 ..< 28 {
		ssf3_test_step(sv, 0, 0, net.SSF3_INPUT_UP, 0)
		if s.fighters[1].y > 90 do break
	}
	testing.expect(t, s.fighters[1].y > 90, "the target is high enough to clear the kick")
	ssf3_test_step(sv, 0, 0, 0, 0, extra0 = net.SSF3_INPUT_KICK)
	for _ in 0 ..< 16 do ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect_value(t, s.fighters[1].health, i32(100))

	// Crouching also ducks under a standing Hadouken at chest height.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	for _ in 0 ..< 8 do ssf3_test_step(sv, 0, 0, net.SSF3_INPUT_DOWN, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, net.SSF3_INPUT_DOWN, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, net.SSF3_INPUT_LIGHT, net.SSF3_INPUT_DOWN, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Special)
	for _ in 0 ..< 150 do ssf3_test_step(sv, 0, 0, net.SSF3_INPUT_DOWN, 0)
	testing.expect_value(t, s.fighters[1].health, i32(100))
}

// Each character's special triggers from its facing-relative direction sequence plus the
// right attack button: Hadouken, Shoryuken, Electric Thunder and Yoga Fire.
@(test)
ssf3_sim_specials :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	s := &sv.gather.ssf3

	// Ryu: Down, Forward + Light -> Hadouken projectile (11).
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, net.SSF3_INPUT_LIGHT, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Special)
	spawned, hit := false, false
	projectile_frame_ok := false
	for _ in 0 ..< 180 {
		ssf3_test_step(sv, 0, 0, 0, 0)
		if s.projectiles[0].active {
			spawned = true
			if !projectile_frame_ok {
				fp := ssf3_frame_of(sv)
				testing.expect_value(t, fp.projectiles[0].active, true)
				testing.expect_value(t, fp.projectiles[0].owner, u8(0))
				testing.expect_value(t, fp.projectiles[0].kind, u8(net.SSF3_Fighter.Ryu))
				testing.expect_value(t, fp.projectiles[0].y, f32(SSF3_PROJECTILE_Y))
				projectile_frame_ok = true
			}
		}
		if s.fighters[1].health < 100 {
			hit = true
			break
		}
	}
	testing.expect(t, spawned, "Hadouken spawns a projectile")
	testing.expect(t, projectile_frame_ok, "the frame carries the projectile")
	testing.expect(t, hit, "Hadouken hits")
	testing.expect_value(t, s.fighters[1].health, i32(91)) // 100 - 9 (Hadouken 11 x 0.8)
	testing.expect_value(t, s.projectiles[0].active, false)

	// Ken: Forward, Down + Heavy -> Shoryuken (14) in close range.
	ssf3_test_match(sv, .Ken, .Ryu)
	ssf3_test_ready_pair(s)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, net.SSF3_INPUT_HEAVY, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Special)
	for _ in 0 ..< 20 {
		if s.fighters[1].health < 100 do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect_value(t, s.fighters[1].health, i32(86)) // 100 - 14

	// Blanka: Down, Down + Light -> Electric Thunder (10) in close range.
	ssf3_test_match(sv, .Blanka, .Ryu)
	ssf3_test_ready_pair(s)
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, net.SSF3_INPUT_LIGHT, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Special)
	for _ in 0 ..< 20 {
		if s.fighters[1].health < 100 do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect_value(t, s.fighters[1].health, i32(90)) // 100 - 10

	// Dhalsim: Back, Down + Heavy -> Yoga Fire projectile (12 base, 10 after the throw ratio); he has the longest reach.
	ssf3_test_match(sv, .Dhalsim, .Ryu)
	ssf3_test_step(sv, net.SSF3_INPUT_LEFT, 0, 0, 0) // back (facing right)
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, net.SSF3_INPUT_HEAVY, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Special)
	spawned = false
	hit = false
	for _ in 0 ..< 180 {
		ssf3_test_step(sv, 0, 0, 0, 0)
		for i in 0 ..< SSF3_PROJECTILES_MAX {
			if s.projectiles[i].active do spawned = true
		}
		if s.fighters[1].health < 100 {
			hit = true
			break
		}
	}
	testing.expect(t, spawned, "Yoga Fire spawns a projectile")
	testing.expect(t, hit, "Yoga Fire reaches across the stage")
	testing.expect_value(t, s.fighters[1].health, i32(90)) // 100 - 10 (Yoga Fire 12 x 0.8)
	testing.expect(t, ssf3_reach(.Dhalsim) > ssf3_reach(.Ryu), "Dhalsim has longer normal reach")

	// The special inputs are forgiving in real play: Ken works with the directions in
	// the other order and from the right-hand fighter (facing left), and Blanka's two
	// Down inputs count when both are pressed with Light on the same tick.
	ssf3_test_match(sv, .Ken, .Ryu)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, net.SSF3_INPUT_HEAVY, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Special)

	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	ssf3_test_step(sv, 0, 0, net.SSF3_INPUT_LEFT, 0) // P2's Forward is left
	ssf3_test_step(sv, 0, 0, net.SSF3_INPUT_LEFT | net.SSF3_INPUT_DOWN, net.SSF3_INPUT_HEAVY)
	testing.expect_value(t, s.fighters[1].attack, net.SSF3_Attack.Special)

	ssf3_test_match(sv, .Blanka, .Ryu)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, net.SSF3_INPUT_LIGHT, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Special)

	// Projectiles leave from the gostek's hand height: standing at the chest, and higher
	// while airborne (the same hand height above the fighter's current y).
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, net.SSF3_INPUT_LIGHT, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Special)
	y_stand := f32(0)
	for _ in 0 ..< 30 {
		ssf3_test_step(sv, 0, 0, 0, 0)
		for i in 0 ..< SSF3_PROJECTILES_MAX {
			if s.projectiles[i].active do y_stand = s.projectiles[i].y
		}
		if y_stand != 0 do break
	}
	testing.expect(t, y_stand > 140.0 && y_stand < 190.0, "standing projectile leaves at hand height")

	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	for _ in 0 ..< 15 do ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	testing.expect(t, !s.fighters[0].grounded, "airborne before the air special")
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN | net.SSF3_INPUT_RIGHT, net.SSF3_INPUT_LIGHT, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Special)
	y_air := f32(0)
	for _ in 0 ..< 30 {
		ssf3_test_step(sv, 0, 0, 0, 0)
		for i in 0 ..< SSF3_PROJECTILES_MAX {
			if s.projectiles[i].active do y_air = s.projectiles[i].y
		}
		if y_air != 0 do break
	}
	testing.expect(t, y_air > y_stand + 30.0, "an airborne projectile leaves from the airborne hand")
}

// Rounds, match end and the tie-breaks: best of three, the 3/2/4-second pauses, the
// total-health tie-break after three rounds, and a drawn match returning the challenger
// to the queue with no result.
@(test)
ssf3_sim_rounds_tiebreak_draw :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	s := &sv.gather.ssf3

	// Decisive 2-0 match: two KO rounds with the champion winning; Match_End holds the
	// result with the champion staying and the loser out, then Waiting clears it.
	ssf3_test_match(sv, .Ryu, .Ken)
	s.fighters[1].health = 0
	ssf3_tick(sv)
	testing.expect_value(t, s.phase, net.SSF3_Phase.Round_End)
	testing.expect_value(t, s.champion_rounds, u8(1))
	testing.expect_value(t, s.challenger_rounds, u8(0))
	testing.expect_value(t, s.fighters[1].state, net.SSF3_Fighter_State.KO)
	f := ssf3_frame_of(sv)
	testing.expect_value(t, f.phase, net.SSF3_Phase.Round_End)
	testing.expect_value(t, f.timer_ticks, u16(SSF3_ROUND_END_TICKS))
	// Round_End pause -> next Countdown -> Fighting.
	s.timer = 1
	ssf3_tick(sv)
	testing.expect_value(t, s.phase, net.SSF3_Phase.Countdown)
	testing.expect_value(t, s.round, 2)
	testing.expect_value(t, s.champion_rounds, u8(1))
	s.timer = 1
	ssf3_tick(sv)
	testing.expect_value(t, s.phase, net.SSF3_Phase.Fighting)
	s.fighters[1].health = 0
	ssf3_tick(sv)
	testing.expect_value(t, s.phase, net.SSF3_Phase.Round_End)
	testing.expect_value(t, s.champion_rounds, u8(2))
	s.timer = 1
	ssf3_tick(sv)
	testing.expect_value(t, s.phase, net.SSF3_Phase.Match_End)
	testing.expect_value(t, s.winner_slot, u8(0))
	testing.expect_value(t, utils.short_string_text(&s.winner_name), "P1")
	testing.expect_value(t, s.winner_fighter, net.SSF3_Fighter.Ryu)
	testing.expect_value(t, utils.short_string_text(&s.loser_name), "P2")
	testing.expect_value(t, s.loser_fighter, net.SSF3_Fighter.Ken)
	testing.expect_value(t, s.champion.slot, u8(0))
	testing.expect_value(t, s.challenger.slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, s.champion_rounds, u8(2))
	testing.expect_value(t, s.challenger_rounds, u8(0))
	testing.expect_value(t, s.winner_mmr, u32(0)) // no accounts -> no rating, result kept
	testing.expect_value(t, s.timer, u16(SSF3_MATCH_END_TICKS))
	st := ssf3_state_of(sv)
	testing.expect_value(t, st.phase, net.SSF3_Phase.Match_End)
	testing.expect_value(t, st.winner_slot, u8(0))
	testing.expect_value(t, st.winner_fighter, net.SSF3_Fighter.Ryu)
	// Match_End pause -> Waiting alone, result cleared.
	s.timer = 1
	ssf3_tick(sv)
	testing.expect_value(t, s.phase, net.SSF3_Phase.Waiting)
	testing.expect_value(t, s.winner_slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, s.winner_name.length, u8(0))
	testing.expect_value(t, s.champion.slot, u8(0))
	testing.expect_value(t, s.challenger.slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, s.champion_rounds, u8(0))
	testing.expect_value(t, s.round, 1)

	// Tie-break after three rounds: champion takes round 1 on health (100 vs 80),
	// challenger takes round 2 (100 vs 50), round 3 is a drawn timeout (100 vs 100).
	// Round wins are 1-1, total health is 250 vs 280, so the challenger wins the match.
	ssf3_test_match(sv, .Ryu, .Ken)
	s.fighters[0].health = 100
	s.fighters[1].health = 80
	s.timer = 1
	ssf3_tick(sv)
	testing.expect_value(t, s.champion_rounds, u8(1))
	testing.expect_value(t, s.total_health[0], i32(100))
	testing.expect_value(t, s.total_health[1], i32(80))
	s.timer = 1
	ssf3_tick(sv) // Round_End -> round 2 Countdown
	s.timer = 1
	ssf3_tick(sv) // Countdown -> Fighting
	testing.expect_value(t, s.phase, net.SSF3_Phase.Fighting)
	s.fighters[0].health = 50
	s.fighters[1].health = 100
	s.timer = 1
	ssf3_tick(sv)
	testing.expect_value(t, s.challenger_rounds, u8(1))
	testing.expect_value(t, s.total_health[0], i32(150))
	testing.expect_value(t, s.total_health[1], i32(180))
	s.timer = 1
	ssf3_tick(sv) // Round_End -> round 3 Countdown
	s.timer = 1
	ssf3_tick(sv) // Countdown -> Fighting
	testing.expect_value(t, s.phase, net.SSF3_Phase.Fighting)
	s.fighters[0].health = 100
	s.fighters[1].health = 100
	s.timer = 1
	ssf3_tick(sv)
	testing.expect_value(t, s.total_health[0], i32(250))
	testing.expect_value(t, s.total_health[1], i32(280))
	s.timer = 1
	ssf3_tick(sv) // Round_End -> Match_End decided on total health
	testing.expect_value(t, s.phase, net.SSF3_Phase.Match_End)
	testing.expect_value(t, s.winner_slot, u8(1)) // the challenger, on total health
	testing.expect_value(t, s.champion.slot, u8(1))
	testing.expect_value(t, s.challenger.slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, utils.short_string_text(&s.winner_name), "P2")
	testing.expect_value(t, utils.short_string_text(&s.loser_name), "P1")
	testing.expect_value(t, s.winner_fighter, net.SSF3_Fighter.Ken)
	testing.expect_value(t, s.loser_fighter, net.SSF3_Fighter.Ryu)

	// Drawn match: three equal-health timeouts, no winner, no rating, champion stays and
	// the challenger goes to the back of the queue (queue was empty, so a rematch next).
	ssf3_test_match(sv, .Ryu, .Ken)
	for round in 1 ..= 3 {
		s.timer = 1
		ssf3_tick(sv) // timeout with equal health: drawn round
		testing.expect_value(t, s.phase, net.SSF3_Phase.Round_End)
		testing.expect_value(t, s.champion_rounds, u8(0))
		testing.expect_value(t, s.challenger_rounds, u8(0))
		testing.expect_value(t, s.total_health[0], i32(100 * round))
		testing.expect_value(t, s.total_health[1], i32(100 * round))
		s.timer = 1
		ssf3_tick(sv) // Round_End -> next Countdown or Match_End
		if round < 3 {
			testing.expect_value(t, s.phase, net.SSF3_Phase.Countdown)
			s.timer = 1
			ssf3_tick(sv) // Countdown -> Fighting
			testing.expect_value(t, s.phase, net.SSF3_Phase.Fighting)
		}
	}
	testing.expect_value(t, s.phase, net.SSF3_Phase.Match_End)
	testing.expect_value(t, s.winner_slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, s.winner_name.length, u8(0))
	testing.expect_value(t, s.champion.slot, u8(0)) // champion stays
	testing.expect_value(t, s.challenger.slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, s.queue_count, 1) // the drawn challenger is back in the queue
	testing.expect_value(t, s.queue[0].slot, u8(1))
	testing.expect_value(t, s.winner_mmr, u32(0))
	s.timer = 1
	ssf3_tick(sv) // Match_End -> next match from the queue
	testing.expect_value(t, s.phase, net.SSF3_Phase.Countdown)
	testing.expect_value(t, s.champion.slot, u8(0))
	testing.expect_value(t, s.challenger.slot, u8(1))
	testing.expect_value(t, s.queue_count, 0)
	testing.expect_value(t, s.winner_slot, u8(SSF3_NO_SLOT))
}

// Forfeits over the direct path: either fighter leaving disconnected during an undecided
// match gives the opponent the result; a champion leaving alone empties SSF3.
@(test)
ssf3_sim_forfeit_and_empty :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	s := &sv.gather.ssf3

	// Champion disconnects during Fighting: challenger wins by forfeit.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_player_left(sv, 0)
	testing.expect_value(t, s.phase, net.SSF3_Phase.Match_End)
	testing.expect_value(t, s.winner_slot, u8(1))
	testing.expect_value(t, utils.short_string_text(&s.winner_name), "P2")
	testing.expect_value(t, utils.short_string_text(&s.loser_name), "P1")
	testing.expect_value(t, s.champion.slot, u8(1))
	testing.expect_value(t, s.challenger.slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, s.champion_rounds, u8(0))
	testing.expect_value(t, s.challenger_rounds, u8(0))
	testing.expect_value(t, s.winner_mmr, u32(0)) // no accounts: result kept, no rating
	f := ssf3_frame_of(sv)
	testing.expect_value(t, f.phase, net.SSF3_Phase.Match_End)
	testing.expect_value(t, f.fighters[0].slot, u8(0)) // the frame still shows both fighters
	testing.expect_value(t, f.fighters[1].slot, u8(1))
	// Match_End -> Waiting with only the winner; then the winner leaves -> inactive.
	s.timer = 1
	ssf3_tick(sv)
	testing.expect_value(t, s.phase, net.SSF3_Phase.Waiting)
	testing.expect_value(t, s.champion.slot, u8(1))
	testing.expect_value(t, s.winner_slot, u8(SSF3_NO_SLOT))
	ssf3_player_left(sv, 1)
	testing.expect(t, !s.active, "the last fighter leaving empties SSF3")
	testing.expect_value(t, s.phase, net.SSF3_Phase.Inactive)
	testing.expect_value(t, s.champion.slot, u8(SSF3_NO_SLOT))

	// Challenger disconnects during the Countdown: the champion wins by forfeit.
	s^ = {}
	s.active = true
	s.phase = .Waiting
	s.round = 1
	s.champion = net.SSF3_Player{slot = 0, fighter = .Ryu, name = sv.players[0].name, primary_power = .Hadouken, secondary_power = .Shoryuken}
	s.challenger = net.SSF3_Player{slot = 1, fighter = .Ken, name = sv.players[1].name, primary_power = .Shoryuken, secondary_power = .Hadouken}
	ssf3_clear_result(s)
	ssf3_begin_match(sv)
	testing.expect_value(t, s.phase, net.SSF3_Phase.Countdown)
	ssf3_player_left(sv, 1)
	testing.expect_value(t, s.phase, net.SSF3_Phase.Match_End)
	testing.expect_value(t, s.winner_slot, u8(0))
	testing.expect_value(t, s.champion.slot, u8(0))
	testing.expect_value(t, s.challenger.slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, utils.short_string_text(&s.winner_name), "P1")
	testing.expect_value(t, utils.short_string_text(&s.loser_name), "P2")
}

// The challenger queue holds at most eight; the ninth challenger is turned away.
@(test)
ssf3_sim_queue_cap :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	for i in 2 ..< 11 {
		sv.players[i].joined = true
		utils.short_string_set(&sv.players[i].name, "Q")
	}
	ssf3_test_match(sv, .Ryu, .Ken)
	s := &sv.gather.ssf3
	testing.expect_value(t, s.phase, net.SSF3_Phase.Fighting)
	for i in 2 ..< 10 {
		ssf3_join(sv, game.Soldier_Id(i), ssf3_primary_power_of(.Ryu), ssf3_secondary_power_of(.Ryu))
	}
	testing.expect_value(t, s.queue_count, SSF3_QUEUE_MAX)
	testing.expect_value(t, s.queue[0].slot, u8(2))
	testing.expect_value(t, s.queue[7].slot, u8(9))
	ssf3_join(sv, game.Soldier_Id(10), ssf3_primary_power_of(.Ken), ssf3_secondary_power_of(.Ken)) // the ninth challenger
	testing.expect_value(t, s.queue_count, SSF3_QUEUE_MAX)
	testing.expect_value(t, s.queue[7].slot, u8(9))
	testing.expect(t, !ssf3_is_participant(s, 10), "the ninth challenger is not in SSF3")
}

// Soldat ground and air movement on the core simulation: run acceleration, stopping,
// hold-W full jump, early-release short hop, air control and solid stage walls.
@(test)
ssf3_sim_momentum_jump_bounds :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	s := &sv.gather.ssf3
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0

	// Run: acceleration builds, the fighter moves, state is Walk.
	before := s.fighters[0].x
	peak_vx := f32(0)
	for _ in 0 ..< 30 {
		ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
		peak_vx = max(peak_vx, s.fighters[0].vx)
	}
	testing.expect(t, s.fighters[0].x > before + 30.0, "running moves the fighter")
	testing.expect(t, peak_vx > 1.5, "run speed builds up")
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Walk)
	// Releasing the key stops on the ground.
	for _ in 0 ..< 5 do ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect(t, abs(s.fighters[0].vx) < 0.01, "ground friction stops the run")
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Idle)

	// Full jump: holding W through the wind-up launches, gravity brings it back down.
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	full_peak := f32(0)
	for _ in 0 ..< 15 {
		ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
		full_peak = max(full_peak, s.fighters[0].y)
	}
	testing.expect(t, !s.fighters[0].grounded && s.fighters[0].y > 0.0, "the jump leaves the ground")
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Jump)
	for _ in 0 ..< 220 {
		ssf3_test_step(sv, 0, 0, 0, 0)
		full_peak = max(full_peak, s.fighters[0].y)
		if s.fighters[0].grounded && s.fighters[0].state == .Idle && s.fighters[0].y <= 0.01 do break
	}
	testing.expect(t, s.fighters[0].grounded, "the full jump lands")
	testing.expect(t, full_peak > 60.0, "holding W gives Soldat's full jump")

	// Short hop: releasing W right after the launch cuts the rise.
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	short_peak := f32(0)
	for k in 0 ..< 220 {
		ssf3_test_step(sv, net.SSF3_INPUT_UP if k < 11 else 0, 0, 0, 0)
		short_peak = max(short_peak, s.fighters[0].y)
	}
	testing.expect(t, short_peak > 0.0 && short_peak < full_peak * 0.5, "releasing W early gives a short hop")

	// Air control: holding a direction in the air builds horizontal speed.
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	for _ in 0 ..< 15 do ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	air_x := s.fighters[0].x
	air_vx := s.fighters[0].vx
	for _ in 0 ..< 25 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	testing.expect(t, s.fighters[0].vx > air_vx + 0.2, "air control speeds the fighter toward the held direction")
	testing.expect(t, s.fighters[0].x > air_x + 5.0, "air drift moves the fighter")

	// Solid core-map walls stop the soldier inside the 0..2000 stage.
	ssf3_test_ready_pair(s)
	s.fighters[0].x = 10.0
	s.fighters[1].x = 1500.0
	for _ in 0 ..< 50 do ssf3_test_step(sv, net.SSF3_INPUT_LEFT, 0, 0, 0)
	testing.expect(t, s.fighters[0].x < 10.0 && s.fighters[0].x >= 0.0, "the left wall stops the fighter")
	testing.expect(t, abs(s.fighters[0].vx) < 0.2, "the wall kills leftward momentum")
	ssf3_test_ready_pair(s)
	s.fighters[0].x = 1990.0
	s.fighters[1].x = 1500.0
	for _ in 0 ..< 50 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	testing.expect(t, s.fighters[0].x > 1990.0 && s.fighters[0].x <= 2000.0, "the right wall stops the fighter")
	testing.expect(t, abs(s.fighters[0].vx) < 0.2, "the wall kills rightward momentum")
}

// Soldat's crouch-run roll: standing still with S stays a crouch; moving with S + a
// direction rolls; attacks/block/secondary are ignored during it; a hit still cancels it.
@(test)
ssf3_sim_roll :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	s := &sv.gather.ssf3
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0

	// Standing still with S: crouch, never a roll.
	for _ in 0 ..< 10 do ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Crouch)
	testing.expect_value(t, s.fighters[0].x, f32(400.0))
	ssf3_test_step(sv, 0, 0, 0, 0)

	// Running and pressing S + direction starts Soldat's roll: it travels right.
	for _ in 0 ..< 30 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	x_before := s.fighters[0].x
	roll_ticks := 0
	for _ in 0 ..< 40 {
		ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_DOWN, 0, 0, 0)
		if s.fighters[0].state == .Roll do roll_ticks += 1
		testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.None)
		testing.expect(t, !s.fighters[0].blocking && s.fighters[0].secondary_cd == 0, "no block or power in a roll")
	}
	testing.expect(t, roll_ticks > 10, "the roll plays through Soldat's roll animation")
	testing.expect(t, s.fighters[0].x > x_before + 30.0, "the roll covers ground")

	// Powers and punches combine with a roll: the attack starts, the roll keeps moving
	// underneath it, and the state is Attack while the attack plays.
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	for _ in 0 ..< 25 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_DOWN, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Roll)
	roll_x := s.fighters[0].x
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_DOWN, net.SSF3_INPUT_SECONDARY, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Attack)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Secondary)
	testing.expect_value(t, s.fighters[0].secondary_cd, SSF3_SECONDARY_COOLDOWN)
	testing.expect_value(t, s.fighters[0].legs, u8(res.Animation_Id.Roll))
	for _ in 0 ..< 5 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_DOWN, 0, 0, 0)
	testing.expect(t, s.fighters[0].x > roll_x + 5.0, "the roll keeps moving during the attack")

	// A roll is not invulnerable: the opponent's low foot kick hits and cancels it.
	ssf3_test_ready_pair(s)
	s.fighters[0].x = 450.0
	s.fighters[1].x = 510.0
	for _ in 0 ..< 8 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_DOWN, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Roll)
	for _ in 0 ..< 30 {
		if s.fighters[0].health < 100 do break
		ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_DOWN, 0, 0, 0, 0, net.SSF3_INPUT_KICK)
	}
	testing.expect(t, s.fighters[0].health < 100, "the low kick hits the rolling fighter")
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Hit)
}

// Punches (light/heavy) and powers combine with movement: running, rolling and airborne
// attacks start without cancelling the core movement, and the fighter keeps moving.
@(test)
ssf3_sim_attack_movement_combo :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	s := &sv.gather.ssf3

	// Running + Heavy: speed keeps going while the attack plays.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	for _ in 0 ..< 20 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	x_before := s.fighters[0].x
	vx_before := abs(s.fighters[0].vx)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, net.SSF3_INPUT_HEAVY, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Heavy)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Attack)
	testing.expect(t, abs(s.fighters[0].vx) > vx_before * 0.8, "running momentum is not cancelled by an attack")
	for _ in 0 ..< 5 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	testing.expect(t, s.fighters[0].x > x_before + 5.0, "the fighter keeps running during the attack")
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Attack)

	// Airborne + Light: the attack starts in the air and air movement continues.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	for _ in 0 ..< 15 do ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	testing.expect(t, !s.fighters[0].grounded, "P1 is airborne")
	x_air := s.fighters[0].x
	ssf3_test_step(sv, 0, net.SSF3_INPUT_LIGHT, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Light)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Attack)
	testing.expect(t, !s.fighters[0].grounded, "the airborne attack keeps the fighter airborne")
	for _ in 0 ..< 8 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	testing.expect(t, s.fighters[0].vx > 0.2 && s.fighters[0].x > x_air + 0.5, "air control continues during an airborne attack")
	testing.expect(t, s.fighters[0].state == .Attack && !s.fighters[0].grounded, "the air attack still plays")

	// Roll + Light (Ken): the roll animation and travel continue under the punch.
	ssf3_test_match(sv, .Ken, .Ryu)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	for _ in 0 ..< 25 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_DOWN, 0, 0, 0)
	x_roll := s.fighters[0].x
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_DOWN, net.SSF3_INPUT_LIGHT, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Light)
	testing.expect_value(t, s.fighters[0].legs, u8(res.Animation_Id.Roll))
	for _ in 0 ..< 4 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_DOWN, 0, 0, 0)
	testing.expect(t, s.fighters[0].x > x_roll + 5.0, "the roll keeps travelling during the light punch")

	// Roll + Heavy (Ryu).
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	for _ in 0 ..< 25 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_DOWN, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_DOWN, net.SSF3_INPUT_HEAVY, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Heavy)
	testing.expect_value(t, s.fighters[0].legs, u8(res.Animation_Id.Roll))

	// Roll + Secondary (Ryu): the power starts and the roll still moves.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	for _ in 0 ..< 25 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_DOWN, 0, 0, 0)
	roll_x := s.fighters[0].x
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_DOWN, net.SSF3_INPUT_SECONDARY, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Secondary)
	for _ in 0 ..< 4 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_DOWN, 0, 0, 0)
	testing.expect(t, s.fighters[0].x > roll_x + 5.0, "the roll keeps travelling during the power")
}

// Final SSF3 tuning: 2x horizontal motion, 6x gravity, 4x side-jump lift. The jet has no
// fuel, so it cannot fly; the normal Soldat jet/backflip move (jet against a side jump)
// keeps its core animation and gets its horizontal speed burst.
@(test)
ssf3_sim_cannonball :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	s := &sv.gather.ssf3

	// Ground jet: no fuel, no flight, no flames.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	f := &s.fighters[0]
	testing.expect_value(t, f.fuel, u8(0))
	lit := false
	for _ in 0 ..< 60 {
		ssf3_test_step(sv, 0, 0, 0, 0, net.SSF3_INPUT_JET)
		if f.jetting do lit = true
	}
	testing.expect(t, f.grounded && f.y <= 0.01, "holding jet on the ground cannot fly")
	testing.expect(t, !lit && f.fuel == 0, "there is no fuel to thrust or flame")
	frame := ssf3_frame_of(sv)
	testing.expect_value(t, frame.fighters[0].jetting, false)
	testing.expect_value(t, frame.fighters[0].fuel, u8(0))
	testing.expect(t, frame.fighters[0].legs <= u8(res.Animation_Id.Yeah), "the frame carries a real Soldat legs animation")

	// Normal running top speed with the final 2x horizontal motion forces.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	f = &s.fighters[0]
	peak_run := f32(0)
	for _ in 0 ..< 80 {
		ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
		peak_run = max(peak_run, f.vx)
	}
	testing.expect(t, peak_run > 5.0 && peak_run < 6.0, "normal running follows the tuned 2x motion")

	// No invented air cannonball: a fresh jet press without Up just does nothing.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	f = &s.fighters[0]
	for _ in 0 ..< 15 do ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	testing.expect(t, !f.grounded && f.y > 0.0, "airborne before the jet press")
	x_before := f.x
	for _ in 0 ..< 5 do ssf3_test_step(sv, 0, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect(t, f.state != .Cannon && !f.jetting, "no custom cannonball state or flame")
	testing.expect(t, abs(f.vx) < 0.5 && f.x < x_before + 3.0, "no custom horizontal burst")

	// The normal Soldat side-jump + jet backflip gets the tuned speed burst.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	f = &s.fighters[0]
	for _ in 0 ..< 30 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_UP, 0, 0, 0)
	testing.expect(t, !f.grounded, "airborne in the side jump")
	testing.expect_value(t, f.legs, u8(res.Animation_Id.Jump_Side))
	ssf3_test_step(sv, net.SSF3_INPUT_LEFT | net.SSF3_INPUT_UP, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect(t, f.legs == u8(res.Animation_Id.Roll_Back) || f.body_anim == u8(res.Animation_Id.Roll_Back),
		"the jet press plays Soldat's Roll_Back backflip")
	testing.expect(t, f.jetting, "the backflip flames")
	testing.expect(t, f.vx < -peak_run * 2.7, "the normal backflip gets its speed boost")
	testing.expect(t, f.state != .Cannon, "the backflip is the normal core move, not a custom state")
}

// Regression: Ryu's Down,Forward+Light and Blanka's Down,Down+Light must still come out
// while running, where the fresh S starts a roll: a fresh light/heavy press matching the
// primary special cancels the roll into the primary Special (normal attacks/secondary
// remain ignored during a roll).
@(test)
ssf3_sim_special_cancels_roll :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	s := &sv.gather.ssf3

	// Ryu: run right, S + Right (the Soldat roll), then Forward + Light cancels it.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 600.0
	for _ in 0 ..< 20 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	testing.expect(t, s.fighters[0].vx > 1.0, "Ryu is running")
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_DOWN, 0, 0, 0) // S while moving -> roll
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Roll)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, net.SSF3_INPUT_LIGHT, 0, 0) // Forward + Light cancels the roll
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Attack)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Special)
	for _ in 0 ..< 80 {
		if s.fighters[1].health < 100 do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect_value(t, s.fighters[1].health, i32(91)) // Hadouken 9 (11 x 0.8)

	// Blanka: run right, S + Right into a roll, then Down, Down + Light cancels it.
	ssf3_test_match(sv, .Blanka, .Ryu)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 500.0
	for _ in 0 ..< 14 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_DOWN, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Roll)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_DOWN, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Roll)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, net.SSF3_INPUT_LIGHT, 0, 0) // Light cancels the roll
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Attack)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Special)
	for _ in 0 ..< 25 {
		if s.fighters[1].health < 100 do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect_value(t, s.fighters[1].health, i32(90)) // Electric Thunder 10
}

// Mouse aim: exactly one AIM_LEFT/AIM_RIGHT bit in Msg_SSF3_Input.dir overrides the
// automatic facing that way; neither bit (or both) keeps facing the opponent. The aim bits
// are ignored by movement and by the direction-symbol/special history.
@(test)
ssf3_sim_aim_facing :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	s := &sv.gather.ssf3
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[0].x = 400.0
	s.fighters[1].x = 450.0

	// Normally P1 (left of P2) faces right.
	ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect(t, !s.fighters[0].facing_left, "P1 auto-faces the opponent on the right")
	testing.expect(t, s.fighters[1].facing_left, "P2 auto-faces the opponent on the left")

	// AIM_LEFT overrides the facing, without moving.
	ssf3_test_step(sv, net.SSF3_INPUT_AIM_LEFT, 0, 0, 0)
	testing.expect(t, s.fighters[0].facing_left, "AIM_LEFT turns P1 away from the opponent")
	testing.expect_value(t, s.fighters[0].x, f32(400.0))
	// AIM_RIGHT on P2 (right of P1) turns P2 away too.
	ssf3_test_step(sv, net.SSF3_INPUT_AIM_LEFT, 0, net.SSF3_INPUT_AIM_RIGHT, 0)
	testing.expect(t, s.fighters[0].facing_left && !s.fighters[1].facing_left, "both aim overrides hold")

	// Movement bits still work alongside an aim bit: RIGHT + AIM_LEFT moves right while
	// facing left. (Movement ignores the aim bits; the core integrates the force next tick.)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_AIM_LEFT, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_AIM_LEFT, 0, 0, 0)
	testing.expect(t, s.fighters[0].facing_left, "the aim override stays while moving")
	testing.expect(t, s.fighters[0].x > 400.0, "movement still follows the low direction bits")

	// Neither aim bit falls back to auto-facing.
	ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect(t, !s.fighters[0].facing_left, "no aim bit falls back to facing the opponent")
	testing.expect(t, s.fighters[1].facing_left, "P2 falls back too")

	// Both aim bits at once are ambiguous and fall back to auto-facing.
	ssf3_test_step(sv, net.SSF3_INPUT_AIM_LEFT | net.SSF3_INPUT_AIM_RIGHT, 0, 0, 0)
	testing.expect(t, !s.fighters[0].facing_left, "both aim bits fall back to auto-facing")

	// With P1 on the right of P2, auto-facing is left; AIM_RIGHT overrides it to right.
	s.fighters[0].x = 500.0
	s.fighters[1].x = 400.0
	ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect(t, s.fighters[0].facing_left, "auto-facing turns left after crossing over")
	ssf3_test_step(sv, net.SSF3_INPUT_AIM_RIGHT, 0, 0, 0)
	testing.expect(t, !s.fighters[0].facing_left, "AIM_RIGHT overrides the left auto-facing")
	ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect(t, s.fighters[0].facing_left, "releasing the aim falls back to auto-facing")

	// The direction-symbol history ignores the aim bits: with facing right, RIGHT +
	// AIM_LEFT is still Forward (not Back), and DOWN + AIM_RIGHT is still Down.
	f := &s.fighters[0]
	f.facing_left = false
	testing.expect_value(t, ssf3_dir_symbol(f, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_AIM_LEFT), u8(SSF3_Dir.Forward))
	testing.expect_value(t, ssf3_dir_symbol(f, net.SSF3_INPUT_DOWN | net.SSF3_INPUT_AIM_RIGHT), u8(SSF3_Dir.Down))
	testing.expect_value(t, ssf3_dir_symbol(f, net.SSF3_INPUT_AIM_LEFT), u8(SSF3_Dir.Neutral))
}

// Solo practice: dummy opponent, no timer/round/match end/rating, continuous KO resets,
// champion-only toggle, live fighter switching, real challenger ending practice and
// champion leave/disconnect leaving SSF3 without a dummy forfeit.
@(test)
ssf3_sim_practice :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	sv.players[2].joined = true
	utils.short_string_set(&sv.players[2].name, "P3")
	s := &sv.gather.ssf3

	// A non-champion cannot start practice from the waiting room.
	ssf3_test_lobby(sv, 0, .Ryu)
	ssf3_practice_action(sv, 1, ssf3_primary_power_of(.Ken), ssf3_secondary_power_of(.Ken))
	testing.expect(t, !s.practice && s.phase == .Waiting && s.active, "a non-champion can't start practice")
	testing.expect_value(t, s.champion.slot, u8(0))
	testing.expect_value(t, s.challenger.slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, s.challenger.name.length, u8(0))

	// The waiting champion starts practice: dummy challenger, countdown, no rounds/result.
	ssf3_practice_action(sv, 0, ssf3_primary_power_of(.Ryu), ssf3_secondary_power_of(.Ryu))
	testing.expect(t, s.practice, "the waiting champion starts practice")
	testing.expect_value(t, s.phase, net.SSF3_Phase.Countdown)
	testing.expect_value(t, s.champion.slot, u8(0))
	testing.expect_value(t, s.champion.fighter, net.SSF3_Fighter.Ryu)
	testing.expect_value(t, s.challenger.slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, s.challenger.fighter, net.SSF3_Fighter.Ryu)
	testing.expect_value(t, utils.short_string_text(&s.challenger.name), SSF3_DUMMY_NAME)
	testing.expect_value(t, s.round, 1)
	testing.expect_value(t, s.champion_rounds, u8(0))
	testing.expect_value(t, s.challenger_rounds, u8(0))
	testing.expect_value(t, s.winner_slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, s.timer, u16(SSF3_COUNTDOWN_TICKS))
	st := ssf3_state_of(sv)
	testing.expect_value(t, st.practice, true)
	testing.expect_value(t, st.phase, net.SSF3_Phase.Countdown)
	testing.expect_value(t, st.challenger.slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, utils.short_string_text(&st.challenger.name), SSF3_DUMMY_NAME)

	// Non-champion cannot toggle/stop practice either.
	ssf3_practice_action(sv, 1, ssf3_primary_power_of(.Ken), ssf3_secondary_power_of(.Ken))
	testing.expect(t, s.practice && s.phase == .Countdown && s.champion.slot == 0, "a non-champion can't stop practice")

	// Champion may switch fighter during the practice countdown; the live fighter follows.
	ssf3_select_powers(sv, 0, .Shoryuken, .Hadouken)
	testing.expect_value(t, s.champion.fighter, net.SSF3_Fighter.Ken)
	testing.expect_value(t, s.fighters[0].character, net.SSF3_Fighter.Ken)
	fr := ssf3_frame_of(sv)
	testing.expect_value(t, fr.phase, net.SSF3_Phase.Countdown)
	testing.expect_value(t, fr.fighters[0].slot, u8(0))
	testing.expect_value(t, fr.fighters[0].character, net.SSF3_Fighter.Ken)
	testing.expect_value(t, fr.fighters[1].slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, fr.fighters[1].character, net.SSF3_Fighter.Ryu)
	testing.expect_value(t, fr.fighters[1].state, net.SSF3_Fighter_State.Idle)

	// Countdown -> Fighting; the practice clock stays full and the dummy stays idle.
	s.timer = 1
	ssf3_tick(sv)
	testing.expect_value(t, s.phase, net.SSF3_Phase.Fighting)
	testing.expect(t, s.practice, "practice is still on in Fighting")
	testing.expect_value(t, s.timer, u16(SSF3_ROUND_SECONDS * game.TICK_RATE))
	for _ in 0 ..< 12 do ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect_value(t, s.fighters[1].x, SSF3_START_X_1)
	testing.expect_value(t, s.fighters[1].y, f32(0.0))
	testing.expect_value(t, s.fighters[1].state, net.SSF3_Fighter_State.Idle)
	testing.expect_value(t, s.fighters[1].attack, net.SSF3_Attack.None)
	testing.expect_value(t, s.fighters[1].health, i32(100))
	testing.expect_value(t, s.fighters[1].vx, f32(0.0))
	testing.expect(t, s.fighters[1].facing_left, "the dummy auto-faces the champion")
	testing.expect_value(t, s.timer, u16(SSF3_ROUND_SECONDS * game.TICK_RATE))
	testing.expect_value(t, s.phase, net.SSF3_Phase.Fighting)

	// The champion's light hit reduces the dummy's health; no round result is recorded.
	s.fighters[0].x = 1450.0
	s.fighters[1].x = 1500.0
	ssf3_test_step(sv, 0, net.SSF3_INPUT_LIGHT, 0, 0)
	for _ in 0 ..< 12 {
		if s.fighters[1].health < 100 do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect_value(t, s.fighters[1].health, i32(96)) // Ken light 4
	testing.expect(t, s.fighters[1].state == .Hit || s.fighters[1].hitstun > 0, "the dummy reacts to the hit")
	testing.expect_value(t, s.phase, net.SSF3_Phase.Fighting)
	testing.expect_value(t, s.practice, true)
	testing.expect_value(t, s.champion_rounds, u8(0))
	testing.expect_value(t, s.challenger_rounds, u8(0))
	testing.expect_value(t, s.timer, u16(SSF3_ROUND_SECONDS * game.TICK_RATE))

	// Switching fighter during practice updates the live character and cancels a running
	// attack from the old fighter; the dummy keeps its health and position.
	dummy_health := s.fighters[1].health
	for _ in 0 ..< 20 {
		if s.fighters[1].hitstun == 0 do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	s.fighters[0].x = 1400.0
	s.fighters[1].x = 1450.0
	ssf3_test_step(sv, 0, net.SSF3_INPUT_LIGHT, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Light)
	ssf3_select_powers(sv, 0, .Electric_Thunder, .Rolling_Attack)
	testing.expect_value(t, s.champion.fighter, net.SSF3_Fighter.Blanka)
	testing.expect_value(t, s.fighters[0].character, net.SSF3_Fighter.Blanka)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.None)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Idle)
	testing.expect_value(t, s.fighters[0].secondary_cd, 0)
	testing.expect_value(t, s.fighters[1].health, dummy_health)
	testing.expect_value(t, s.fighters[1].x, f32(1450.0))
	testing.expect_value(t, s.fighters[1].character, net.SSF3_Fighter.Ryu)
	testing.expect_value(t, s.phase, net.SSF3_Phase.Fighting)
	testing.expect_value(t, s.practice, true)

	// A KO in practice resets both fighters immediately and keeps Fighting: health,
	// positions, cooldowns and projectiles reset; no round win, timer back to full.
	s.fighters[0].secondary_cd = 77
	s.fighters[0].x = 1400.0
	s.fighters[1].x = 1450.0
	s.fighters[1].health = 1
	ssf3_test_step(sv, 0, net.SSF3_INPUT_LIGHT, 0, 0) // Blanka light 4 -> KO at frame 4
	for _ in 0 ..< 12 {
		if s.fighters[1].health == SSF3_START_HEALTH do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect_value(t, s.phase, net.SSF3_Phase.Fighting)
	testing.expect_value(t, s.practice, true)
	testing.expect_value(t, s.fighters[0].health, i32(100))
	testing.expect_value(t, s.fighters[1].health, i32(100))
	testing.expect_value(t, s.fighters[0].x, SSF3_START_X_0)
	testing.expect_value(t, s.fighters[1].x, SSF3_START_X_1)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Idle)
	testing.expect_value(t, s.fighters[1].state, net.SSF3_Fighter_State.Idle)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.None)
	testing.expect_value(t, s.fighters[0].secondary_cd, 0)
	testing.expect_value(t, s.fighters[0].character, net.SSF3_Fighter.Blanka)
	testing.expect_value(t, s.fighters[1].slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, utils.short_string_text(&s.fighters[1].name), SSF3_DUMMY_NAME)
	testing.expect_value(t, s.timer, u16(SSF3_ROUND_SECONDS * game.TICK_RATE))
	testing.expect_value(t, s.champion_rounds, u8(0))
	testing.expect_value(t, s.challenger_rounds, u8(0))
	testing.expect_value(t, s.winner_slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, s.round, 1)
	testing.expect_value(t, s.active, true)

	// The practice timer never runs out and practice never enters Round_End/Match_End.
	for _ in 0 ..< 3700 do ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect_value(t, s.phase, net.SSF3_Phase.Fighting)
	testing.expect_value(t, s.practice, true)
	testing.expect_value(t, s.timer, u16(SSF3_ROUND_SECONDS * game.TICK_RATE))
	testing.expect_value(t, ssf3_frame_of(sv).timer_ticks, u16(SSF3_ROUND_SECONDS * game.TICK_RATE))
	testing.expect_value(t, s.champion_rounds, u8(0))
	testing.expect_value(t, s.challenger_rounds, u8(0))

	// .Practice again stops it: champion waits alone, dummy and rounds cleared.
	ssf3_practice_action(sv, 0, ssf3_primary_power_of(.Ryu), ssf3_secondary_power_of(.Ryu))
	testing.expect(t, !s.practice && s.phase == .Waiting, "the champion's second .Practice stops practice")
	testing.expect_value(t, s.champion.slot, u8(0))
	testing.expect_value(t, s.champion.fighter, net.SSF3_Fighter.Blanka)
	testing.expect_value(t, s.challenger.slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, s.challenger.name.length, u8(0))
	testing.expect_value(t, s.champion_rounds, u8(0))
	testing.expect_value(t, s.challenger_rounds, u8(0))
	testing.expect_value(t, s.winner_slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, s.timer, u16(0))
	testing.expect_value(t, ssf3_state_of(sv).practice, false)

	// A real challenger joining during practice ends it and starts a normal rated match;
	// the champion's switched fighter is kept.
	ssf3_practice_action(sv, 0, ssf3_primary_power_of(.Ryu), ssf3_secondary_power_of(.Ryu))
	testing.expect(t, s.practice && s.phase == .Countdown, "practice started again")
	testing.expect_value(t, s.champion.fighter, net.SSF3_Fighter.Blanka) // action fighter ignored for the waiting champion
	ssf3_join(sv, 1, ssf3_primary_power_of(.Ken), ssf3_secondary_power_of(.Ken))
	testing.expect(t, !s.practice, "a real challenger ends practice")
	testing.expect_value(t, s.phase, net.SSF3_Phase.Countdown)
	testing.expect_value(t, s.champion.slot, u8(0))
	testing.expect_value(t, s.champion.fighter, net.SSF3_Fighter.Blanka)
	testing.expect_value(t, s.challenger.slot, u8(1))
	testing.expect_value(t, s.challenger.fighter, net.SSF3_Fighter.Ken)
	testing.expect_value(t, utils.short_string_text(&s.challenger.name), "P2")
	testing.expect_value(t, s.timer, u16(SSF3_COUNTDOWN_TICKS))
	testing.expect_value(t, s.round, 1)
	testing.expect_value(t, s.champion_rounds, u8(0))
	testing.expect_value(t, s.challenger_rounds, u8(0))
	rf := ssf3_frame_of(sv)
	testing.expect_value(t, rf.fighters[0].character, net.SSF3_Fighter.Blanka)
	testing.expect_value(t, rf.fighters[1].slot, u8(1))
	testing.expect_value(t, rf.fighters[1].character, net.SSF3_Fighter.Ken)
	s.timer = 1
	ssf3_tick(sv)
	ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect_value(t, s.phase, net.SSF3_Phase.Fighting)
	testing.expect_value(t, s.practice, false)
	testing.expect_value(t, s.timer, u16(SSF3_ROUND_SECONDS * game.TICK_RATE - 1))
	// Neither the champion nor the challenger can start practice during a rated match.
	ssf3_practice_action(sv, 0, ssf3_primary_power_of(.Ryu), ssf3_secondary_power_of(.Ryu))
	ssf3_practice_action(sv, 1, ssf3_primary_power_of(.Ryu), ssf3_secondary_power_of(.Ryu))
	testing.expect(t, !s.practice && s.phase == .Fighting && s.champion.slot == 0 && s.challenger.slot == 1, "practice is unavailable during a rated match")

	// Champion .Leave during practice leaves SSF3 normally: no dummy forfeit, no result,
	// no rating state; the lobby goes inactive and the idle deathmatch can restart.
	ssf3_test_lobby(sv, 0, .Ryu)
	ssf3_practice_action(sv, 0, ssf3_primary_power_of(.Ryu), ssf3_secondary_power_of(.Ryu))
	s.timer = 1
	ssf3_tick(sv)
	ssf3_leave(sv, 0)
	testing.expect(t, !s.active, "the champion leaving practice empties SSF3")
	testing.expect_value(t, s.phase, net.SSF3_Phase.Inactive)
	testing.expect_value(t, s.practice, false)
	testing.expect_value(t, s.champion.slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, s.challenger.slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, s.winner_slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, s.winner_name.length, u8(0))
	testing.expect_value(t, s.loser_name.length, u8(0))
	testing.expect_value(t, s.champion_rounds, u8(0))
	testing.expect_value(t, s.challenger_rounds, u8(0))

	// Champion disconnecting during practice promotes the queued challenger instead:
	// still no forfeit, dummy win or practice left behind.
	ssf3_test_lobby(sv, 0, .Ryu)
	s.queue[0] = net.SSF3_Player{slot = 1, fighter = .Ken, name = sv.players[1].name, primary_power = .Shoryuken, secondary_power = .Hadouken}
	s.queue_count = 1
	ssf3_practice_action(sv, 0, ssf3_primary_power_of(.Ryu), ssf3_secondary_power_of(.Ryu))
	s.timer = 1
	ssf3_tick(sv)
	ssf3_player_left(sv, 0)
	testing.expect(t, s.active && !s.practice, "disconnecting in practice leaves SSF3 normally")
	testing.expect_value(t, s.phase, net.SSF3_Phase.Waiting)
	testing.expect_value(t, s.champion.slot, u8(1))
	testing.expect_value(t, s.champion.fighter, net.SSF3_Fighter.Ken)
	testing.expect_value(t, s.challenger.slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, s.queue_count, 0)
	testing.expect_value(t, s.winner_slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, s.champion_rounds, u8(0))
	testing.expect_value(t, s.challenger_rounds, u8(0))
	testing.expect_value(t, ssf3_state_of(sv).practice, false)

	// Active with no champion (defensive): the sender becomes champion and starts practice.
	s^ = {}
	s.active = true
	s.phase = .Waiting
	s.round = 1
	s.champion = ssf3_player_empty()
	s.challenger = ssf3_player_empty()
	for i in 0 ..< SSF3_QUEUE_MAX do s.queue[i] = ssf3_player_empty()
	ssf3_clear_result(s)
	ssf3_practice_action(sv, 1, ssf3_primary_power_of(.Ken), ssf3_secondary_power_of(.Ken))
	testing.expect(t, s.active && s.practice, "a sender becomes champion and starts practice when there was none")
	testing.expect_value(t, s.phase, net.SSF3_Phase.Countdown)
	testing.expect_value(t, s.champion.slot, u8(1))
	testing.expect_value(t, s.champion.fighter, net.SSF3_Fighter.Ken)
	testing.expect_value(t, s.challenger.slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, utils.short_string_text(&s.challenger.name), SSF3_DUMMY_NAME)
}

// Secondary powers: per-character hit/range/damage, 180-tick cooldown with secondary_cd in
// the frame, a second press during cooldown refused and ready again at 0, and the cooldown
// reset by a new round.
@(test)
ssf3_sim_secondary :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	s := &sv.gather.ssf3

	// Ryu: rising Shoryuken, 15 damage, strong hitstun, ~75 close range.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	ssf3_test_step(sv, 0, net.SSF3_INPUT_SECONDARY, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Secondary)
	testing.expect_value(t, s.fighters[0].secondary_cd, SSF3_SECONDARY_COOLDOWN)
	testing.expect(t, !s.fighters[0].grounded && s.fighters[0].y > 0.0, "Ryu's Shoryuken hops upward")
	f := ssf3_frame_of(sv)
	testing.expect_value(t, f.fighters[0].state, net.SSF3_Fighter_State.Attack)
	testing.expect_value(t, f.fighters[0].attack, net.SSF3_Attack.Secondary)
	testing.expect_value(t, f.fighters[0].secondary_cd, u16(SSF3_SECONDARY_COOLDOWN))
	testing.expect_value(t, f.fighters[0].timer, u16(0))
	cd_start := s.fighters[0].secondary_cd
	for _ in 0 ..< 20 {
		if s.fighters[1].health < 100 do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect_value(t, s.fighters[1].health, i32(85)) // 100 - 15
	testing.expect_value(t, s.fighters[1].hitstun, 32) // strong hitstun at the hit tick
	testing.expect(t, s.fighters[0].secondary_cd < cd_start && s.fighters[0].secondary_cd > 0, "the cooldown counts down")
	// Out of its ~75 reach: no damage, but the attempt still spends the cooldown.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 500.0 // 100 away from P1 at 400
	ssf3_test_step(sv, 0, net.SSF3_INPUT_SECONDARY, 0, 0)
	for _ in 0 ..< 25 do ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect_value(t, s.fighters[1].health, i32(100))
	testing.expect(t, s.fighters[0].secondary_cd > 0, "the missed Shoryuken spent its cooldown")

	// Ken: fast Hadouken projectile, 12 damage, kind = Ken.
	ssf3_test_match(sv, .Ken, .Ryu)
	ssf3_test_ready_pair(s)
	s.fighters[0].x = 400.0
	s.fighters[1].x = 600.0
	ssf3_test_step(sv, 0, net.SSF3_INPUT_SECONDARY, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Secondary)
	testing.expect_value(t, s.fighters[0].secondary_cd, SSF3_SECONDARY_COOLDOWN)
	kf := ssf3_frame_of(sv)
	testing.expect_value(t, kf.fighters[0].state, net.SSF3_Fighter_State.Attack)
	testing.expect_value(t, kf.fighters[0].attack, net.SSF3_Attack.Secondary)
	proj_seen := false
	for _ in 0 ..< 40 {
		ssf3_test_step(sv, 0, 0, 0, 0)
		pf := ssf3_frame_of(sv)
		for p in pf.projectiles {
			if p.active && p.owner == 0 {
				testing.expect_value(t, p.kind, u8(net.SSF3_Fighter.Ken))
				proj_seen = true
			}
		}
		if s.fighters[1].health < 100 do break
	}
	testing.expect(t, proj_seen, "Ken's second power is a Hadouken projectile")
	testing.expect_value(t, s.fighters[1].health, i32(90)) // 100 - 10 (Hadouken 12 x 0.8)

	// Blanka: Rolling Attack, 13 damage, moves forward into its ~85 range.
	ssf3_test_match(sv, .Blanka, .Ryu)
	ssf3_test_ready_pair(s)
	s.fighters[0].x = 400.0
	s.fighters[1].x = 500.0
	ssf3_test_step(sv, 0, net.SSF3_INPUT_SECONDARY, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Secondary)
	testing.expect_value(t, s.fighters[0].secondary_cd, SSF3_SECONDARY_COOLDOWN)
	for _ in 0 ..< 25 {
		if s.fighters[1].health < 100 do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect_value(t, s.fighters[1].health, i32(87)) // 100 - 13
	testing.expect(t, s.fighters[0].x > 410.0, "the Rolling Attack moved forward")

	// Dhalsim: Yoga Flame, 13 damage, ~150 range; missed at 200.
	ssf3_test_match(sv, .Dhalsim, .Ryu)
	ssf3_test_ready_pair(s)
	s.fighters[0].x = 400.0
	s.fighters[1].x = 540.0
	ssf3_test_step(sv, 0, net.SSF3_INPUT_SECONDARY, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Secondary)
	for _ in 0 ..< 25 {
		if s.fighters[1].health < 100 do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect_value(t, s.fighters[1].health, i32(87)) // 100 - 13
	ssf3_test_match(sv, .Dhalsim, .Ryu)
	ssf3_test_ready_pair(s)
	s.fighters[0].x = 400.0
	s.fighters[1].x = 600.0 // 200 away, beyond ~150
	ssf3_test_step(sv, 0, net.SSF3_INPUT_SECONDARY, 0, 0)
	for _ in 0 ..< 25 do ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect_value(t, s.fighters[1].health, i32(100))
	testing.expect(t, s.fighters[0].secondary_cd > 0, "the missed Yoga Flame spent its cooldown")

	// Cooldown: U during the cooldown is refused, the cooldown keeps counting, and the
	// power is ready again at 0.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	ssf3_test_step(sv, 0, net.SSF3_INPUT_SECONDARY, 0, 0)
	testing.expect_value(t, s.fighters[0].secondary_cd, SSF3_SECONDARY_COOLDOWN)
	for _ in 0 ..< 40 {
		if s.fighters[0].attack == .None do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.None)
	testing.expect(t, s.fighters[0].secondary_cd > 0, "the cooldown is still running after the attack")
	cd_before := s.fighters[0].secondary_cd
	ssf3_test_step(sv, 0, net.SSF3_INPUT_SECONDARY, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.None) // refused while cooling down
	testing.expect_value(t, s.fighters[0].secondary_cd, cd_before - 1)
	testing.expect_value(t, s.fighters[1].health, i32(85))
	for _ in 0 ..< 200 {
		if s.fighters[0].secondary_cd == 0 do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect_value(t, s.fighters[0].secondary_cd, 0)
	testing.expect_value(t, ssf3_frame_of(sv).fighters[0].secondary_cd, u16(0))
	// Close the distance (the first hit pushed P2 back) and use it again.
	s.fighters[0].x = 400.0
	s.fighters[1].x = 450.0
	ssf3_test_step(sv, 0, net.SSF3_INPUT_SECONDARY, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Secondary)
	testing.expect_value(t, s.fighters[0].secondary_cd, SSF3_SECONDARY_COOLDOWN)
	for _ in 0 ..< 20 {
		if s.fighters[1].health < 85 do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect_value(t, s.fighters[1].health, i32(70)) // 85 - 15

	// A new round resets the cooldown to 0.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	ssf3_test_step(sv, 0, net.SSF3_INPUT_SECONDARY, 0, 0)
	testing.expect_value(t, s.fighters[0].secondary_cd, SSF3_SECONDARY_COOLDOWN)
	s.fighters[1].health = 0
	ssf3_tick(sv)
	testing.expect_value(t, s.phase, net.SSF3_Phase.Round_End)
	testing.expect_value(t, s.fighters[0].secondary_cd, 0)
	testing.expect_value(t, ssf3_frame_of(sv).fighters[0].secondary_cd, u16(0))
	s.timer = 1
	ssf3_tick(sv) // Round_End -> round 2 Countdown
	s.timer = 1
	ssf3_tick(sv) // Countdown -> Fighting
	testing.expect_value(t, s.phase, net.SSF3_Phase.Fighting)
	testing.expect_value(t, s.fighters[0].secondary_cd, 0)
	ssf3_test_ready_pair(s)
	ssf3_test_step(sv, 0, net.SSF3_INPUT_SECONDARY, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Secondary)
	testing.expect_value(t, s.fighters[0].secondary_cd, SSF3_SECONDARY_COOLDOWN)
}

// The secondary power can start while running, rolling, prone or airborne (combining
// with the movement), but not while another attack, hitstun, block or blockstun locks it.
@(test)
ssf3_sim_secondary_locked_states :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	s := &sv.gather.ssf3

	// During an attack.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	ssf3_test_step(sv, 0, net.SSF3_INPUT_LIGHT, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Light)
	ssf3_test_step(sv, 0, net.SSF3_INPUT_LIGHT | net.SSF3_INPUT_SECONDARY, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Light)
	testing.expect_value(t, s.fighters[0].secondary_cd, 0)

	// During a Soldat roll (S + direction while running): the power starts and the roll
	// keeps going underneath it.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	for _ in 0 ..< 25 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_DOWN, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Roll)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_DOWN, net.SSF3_INPUT_SECONDARY, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Attack)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Secondary)
	testing.expect_value(t, s.fighters[0].secondary_cd, SSF3_SECONDARY_COOLDOWN)
	testing.expect_value(t, s.fighters[0].legs, u8(res.Animation_Id.Roll))

	// Airborne: the power starts in the air, combining with the jump.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	for _ in 0 ..< 15 do ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	testing.expect(t, !s.fighters[0].grounded && s.fighters[0].state == .Jump, "P1 is airborne")
	ssf3_test_step(sv, 0, net.SSF3_INPUT_SECONDARY, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Attack)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Secondary)
	testing.expect_value(t, s.fighters[0].secondary_cd, SSF3_SECONDARY_COOLDOWN)
	testing.expect(t, !s.fighters[0].grounded, "the airborne attack does not ground the fighter")

	// Holding block.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	ssf3_test_step(sv, 0, net.SSF3_INPUT_BLOCK | net.SSF3_INPUT_SECONDARY, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Block)
	testing.expect_value(t, s.fighters[0].secondary_cd, 0)


	// During hitstun: P2's light hits P1; P1's fresh U is ignored.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[0].x = 450.0
	s.fighters[1].x = 400.0
	ssf3_test_step(sv, 0, 0, 0, net.SSF3_INPUT_LIGHT)
	for _ in 0 ..< 12 {
		if s.fighters[0].health < 100 do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect_value(t, s.fighters[0].health, i32(96)) // Ken's light
	testing.expect(t, s.fighters[0].hitstun > 0, "P1 is in hitstun")
	ssf3_test_step(sv, 0, net.SSF3_INPUT_SECONDARY, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Hit)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.None)
	testing.expect_value(t, s.fighters[0].secondary_cd, 0)

	// During blockstun: P1 blocks P2's light, then releases block and presses U while
	// still in blockstun; the U is ignored.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[0].x = 400.0
	s.fighters[1].x = 450.0
	ssf3_test_step(sv, 0, net.SSF3_INPUT_BLOCK, 0, net.SSF3_INPUT_LIGHT)
	for _ in 0 ..< 12 {
		if s.fighters[0].blockstun > 0 do break
		ssf3_test_step(sv, 0, net.SSF3_INPUT_BLOCK, 0, 0)
	}
	testing.expect(t, s.fighters[0].blockstun > 0, "P1 is in blockstun")
	testing.expect_value(t, s.fighters[0].health, i32(99)) // 20% of Ken's 4 -> min 1
	ssf3_test_step(sv, 0, net.SSF3_INPUT_SECONDARY, 0, 0)
	testing.expect(t, s.fighters[0].state == .Block && s.fighters[0].blockstun > 0, "still in blockstun")
	testing.expect_value(t, s.fighters[0].secondary_cd, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.None)
}

// ── Real-socket helpers ───────────────────────────────────────────────────────────

ssf3_test_dm_count :: proc(sv: ^Server) -> int {
	n := 0
	for &player in sv.players do if player.joined && player.dm_joined do n += 1
	return n
}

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

// Skip the current Countdown (or Round_End/Match_End pause) by running out its timer, then
// pump until `phase` is reached.
ssf3_skip_to :: proc(sv: ^Server, live: []^GTest_Client, phase: net.SSF3_Phase) -> bool {
	sv.gather.ssf3.timer = 1
	return ssf3_wait_phase(sv, live, phase, 20)
}

// ── Lobby, wiring, winner-stays and ratings over real sockets ─────────────────────

// Join/queue/champion/winner-stays/next challenger with the full wire: concurrent
// deathmatch (joins allowed, only the joiner's place left), state and frame messages to
// players and spectators, input accepted only from the two fighters, fighter selection
// rules, Match_End result and MMR rows, loser rejoin, champion select and queue promotion.
@(test)
ssf3_lobby_queue_match_mmr :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_ssf3_lobby_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	names := [6]string{"P1", "P2", "P3", "P4", "P5", "P6"}
	tokens := [6]string{"ss1", "ss2", "ss3", "ss4", "ss5", "ss6"}
	ids: [6]i64
	for i in 0 ..< 6 {
		ids[i] = gtest_seed_account(&db, names[i], tokens[i], 1000, now)
		testing.expectf(t, ids[i] != 0, "seed %s", names[i])
	}
	gather_db_close(&db)

	config: res.Server_Config
	sv := gtest_start_gather(t, &config, SSF3_TEST_PORT_1, db_path)
	defer free(sv)
	defer server_destroy(sv)

	clients: [5]^GTest_Client
	for i in 0 ..< 5 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], SSF3_TEST_PORT_1), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([dynamic]^GTest_Client)
	defer delete(live)
	for c in clients do append(&live, c)
	testing.expect(t, ssf3_clients_ready(sv, live[:]), "all five connected")
	p1, p2, p3, p4, p5 := clients[0], clients[1], clients[2], clients[3], clients[4]

	// SSF3 starts inactive and is told to the joining players.
	for c in live {
		testing.expectf(t, c.has_ssf3_state && !c.ssf3_state.active && c.ssf3_state.phase == .Inactive, "%s starts with SSF3 inactive", c.name)
	}

	// Two players in the idle deathmatch; P1's SSF3 join leaves only P1's deathmatch
	// place, so SSF3 starts while the deathmatch round stays alive for P2.
	gtest_action(p1, .Join_Deathmatch, 0)
	gtest_action(p2, .Join_Deathmatch, 0)
	for _ in 0 ..< 60 {
		gtest_pump(sv, live[:], 1)
		if !server_paused(sv) do break
	}
	testing.expect(t, !server_paused(sv), "the idle deathmatch plays")
	testing.expect(t, sv.players[p1.slot].dm_joined && sv.players[p2.slot].dm_joined, "P1 and P2 are in the deathmatch")
	gtest_ssf3_action(p1, .Join, .Ryu)
	for _ in 0 ..< 60 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.ssf3.active do break
	}
	testing.expect(t, sv.gather.ssf3.active, "the first SSF3 join activates SSF3")
	testing.expect_value(t, sv.gather.ssf3.phase, net.SSF3_Phase.Waiting)
	testing.expect_value(t, sv.gather.ssf3.champion.slot, u8(p1.slot))
	testing.expect_value(t, sv.gather.ssf3.champion.fighter, net.SSF3_Fighter.Ryu)
	testing.expect_value(t, sv.gather.ssf3.challenger.slot, u8(SSF3_NO_SLOT))
	testing.expect(t, !sv.players[p1.slot].dm_joined && sv.players[p2.slot].dm_joined, "only the SSF3 joiner left the deathmatch")
	gtest_action(p1, .Join_Deathmatch, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect(t, !sv.players[p1.slot].dm_joined && gtest_chat_text_has(p1, "Leave SSF3 before joining the deathmatch"), "an SSF3 player is refused a deathmatch join")
	testing.expect_value(t, ssf3_test_dm_count(sv), 1)
	testing.expect_value(t, sv.gather.dm_recorded, false)
	_, dm_ended := sv.game.round.phase.(game.Ended)
	testing.expect(t, !dm_ended, "the idle deathmatch round was not stopped")
	testing.expect(t, server_paused(sv), "the deathmatch pauses with one player left")
	dm_rounds, _, dm_rounds_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM deathmatch_rounds", nil)
	testing.expect(t, dm_rounds_ok)
	testing.expect_value(t, dm_rounds, i64(0)) // the round is still running, not saved yet
	// The state reached every client, including the spectators.
	gtest_pump(sv, live[:], 6)
	for c in live {
		testing.expectf(t, c.ssf3_state.active && c.ssf3_state.phase == .Waiting && c.ssf3_state.champion.slot == u8(p1.slot), "%s saw SSF3 waiting with P1", c.name)
		testing.expect_value(t, c.ssf3_state.champion.fighter, net.SSF3_Fighter.Ryu)
	}
	// Deathmatch joins keep working while SSF3 runs; two more players resume the round.
	gtest_action(p3, .Join_Deathmatch, 0)
	gtest_pump(sv, live[:], 10)
	testing.expect(t, sv.players[p3.slot].dm_joined, "deathmatch joins work while SSF3 runs")
	gtest_action(p5, .Join_Deathmatch, 0)
	gtest_pump(sv, live[:], 10)
	testing.expect(t, sv.players[p5.slot].dm_joined, "a third deathmatch player joins alongside SSF3")
	testing.expect(t, !server_paused(sv) && sv.gather.ssf3.active, "SSF3 and the deathmatch are both live")

	// P2 joins as the challenger: P2 leaves the deathmatch, while P3 and P5 keep it
	// playing through the SSF3 Countdown and match.
	gtest_ssf3_action(p2, .Join, .Ken)
	testing.expect(t, ssf3_wait_phase(sv, live[:], .Countdown, 60), "the second join starts the Countdown")
	testing.expect(t, !sv.players[p2.slot].dm_joined, "the SSF3 challenger left the deathmatch")
	testing.expect_value(t, ssf3_test_dm_count(sv), 2)
	_, dm_playing := sv.game.round.phase.(game.Playing)
	testing.expect(t, dm_playing, "the deathmatch keeps playing while SSF3 counts down")
	testing.expect_value(t, sv.gather.ssf3.champion.slot, u8(p1.slot))
	testing.expect_value(t, sv.gather.ssf3.challenger.slot, u8(p2.slot))
	testing.expect_value(t, sv.gather.ssf3.challenger.fighter, net.SSF3_Fighter.Ken)
	testing.expect_value(t, sv.gather.ssf3.round, 1)
	gtest_pump(sv, live[:], 4)
	for c in live {
		testing.expectf(t, c.ssf3_state.phase == .Countdown && c.ssf3_state.challenger.slot == u8(p2.slot), "%s saw the Countdown", c.name)
		testing.expectf(t, c.has_ssf3_frame && c.ssf3_frame.phase == .Countdown, "%s gets Countdown frames", c.name)
		testing.expect_value(t, c.ssf3_frame.fighters[0].slot, u8(p1.slot))
		testing.expect_value(t, c.ssf3_frame.fighters[1].slot, u8(p2.slot))
		testing.expect_value(t, c.ssf3_frame.fighters[0].character, net.SSF3_Fighter.Ryu)
		testing.expect_value(t, c.ssf3_frame.fighters[1].character, net.SSF3_Fighter.Ken)
		testing.expect_value(t, c.ssf3_frame.fighters[0].health, u16(100))
		testing.expect_value(t, c.ssf3_frame.fighters[0].x, f32(SSF3_START_X_0))
		testing.expect_value(t, c.ssf3_frame.fighters[1].x, f32(SSF3_START_X_1))
		testing.expect_value(t, c.ssf3_frame.fighters[0].secondary_cd, u16(0))
	}
	// Wire frame fields round-trip with non-zero values (Countdown frames read the sim
	// state directly; cooldown does not count down until Fighting). Wait for the frame to
	// reach every client instead of assuming a fixed network delay (Windows runners can be
	// slower than three pumped ticks).
	sv.gather.ssf3.fighters[0].secondary_cd = 42
	for _ in 0 ..< 60 {
		gtest_pump(sv, live[:], 1)
		seen := true
		for c in live do seen &&= c.ssf3_frame.fighters[0].secondary_cd == 42
		if seen do break
	}
	for c in live {
		testing.expect_value(t, c.ssf3_frame.fighters[0].secondary_cd, u16(42))
		testing.expect_value(t, c.ssf3_frame.fighters[1].secondary_cd, u16(0))
	}
	sv.gather.ssf3.fighters[0].secondary_cd = 0
	for _ in 0 ..< 60 {
		gtest_pump(sv, live[:], 1)
		seen := true
		for c in live do seen &&= c.ssf3_frame.fighters[0].secondary_cd == 0
		if seen do break
	}

	// A player who connects while the match is already counting down is told the current
	// state on hello and then receives the frames too.
	p6 := new(GTest_Client)
	testing.expect(t, gtest_open(p6, names[5], tokens[5], SSF3_TEST_PORT_1), "connect P6 late")
	defer free(p6)
	defer if p6.link.host != nil do net.net_close(&p6.link)
	append(&live, p6)
	for _ in 0 ..< 200 {
		gtest_pump(sv, live[:], 1)
		if p6.welcomed && p6.has_ssf3_state do break
	}
	testing.expect(t, p6.welcomed && p6.has_ssf3_state, "the late joiner is told the SSF3 state")
	testing.expect_value(t, p6.ssf3_state.active, true)
	testing.expect_value(t, p6.ssf3_state.phase, net.SSF3_Phase.Countdown)
	testing.expect_value(t, p6.ssf3_state.champion.slot, u8(p1.slot))
	testing.expect_value(t, p6.ssf3_state.challenger.slot, u8(p2.slot))
	for _ in 0 ..< 10 {
		gtest_pump(sv, live[:], 1)
		if p6.has_ssf3_frame do break
	}
	testing.expect(t, p6.has_ssf3_frame && p6.ssf3_frame.phase == .Countdown, "the late joiner gets frames")
	testing.expect_value(t, p6.ssf3_frame.fighters[0].slot, u8(p1.slot))
	testing.expect_value(t, p6.ssf3_frame.fighters[1].slot, u8(p2.slot))
	// The late joiner can enter the deathmatch while SSF3 runs; with P5 it makes two
	// players, so the deathmatch stays live.
	gtest_action(p6, .Join_Deathmatch, 0)
	gtest_pump(sv, live[:], 10)
	testing.expect(t, sv.players[p6.slot].dm_joined, "the late joiner joined the deathmatch while SSF3 runs")
	testing.expect(t, ssf3_test_dm_count(sv) >= 2 && !server_paused(sv), "the deathmatch keeps playing with P3, P5 and P6")

	// P3 and P4 join the challenger queue (P2 is the challenger, not in the queue).
	gtest_ssf3_action(p3, .Join, .Blanka)
	gtest_pump(sv, live[:], 6)
	gtest_ssf3_action(p4, .Join, .Dhalsim)
	gtest_pump(sv, live[:], 6)
	testing.expect_value(t, sv.gather.ssf3.queue_count, 2)
	testing.expect_value(t, sv.gather.ssf3.queue[0].slot, u8(p3.slot))
	testing.expect_value(t, sv.gather.ssf3.queue[0].fighter, net.SSF3_Fighter.Blanka)
	testing.expect_value(t, sv.gather.ssf3.queue[1].slot, u8(p4.slot))
	testing.expect_value(t, sv.gather.ssf3.queue[1].fighter, net.SSF3_Fighter.Dhalsim)
	testing.expect_value(t, p5.ssf3_state.queue_count, u8(2))

	// Power selection: a queue member may change loadout; fighters in the match may not;
	// a spectator can't pick yet.
	gtest_ssf3_action(p3, .Select_Fighter, .Dhalsim)
	gtest_pump(sv, live[:], 6)
	testing.expect_value(t, sv.gather.ssf3.queue[0].fighter, net.SSF3_Fighter.Dhalsim)
	gtest_ssf3_action(p2, .Select_Fighter, .Ryu)
	gtest_ssf3_action(p1, .Select_Fighter, .Blanka)
	gtest_pump(sv, live[:], 6)
	testing.expect_value(t, sv.gather.ssf3.challenger.fighter, net.SSF3_Fighter.Ken)
	testing.expect_value(t, sv.gather.ssf3.champion.fighter, net.SSF3_Fighter.Ryu)
	testing.expect(t, gtest_chat_text_has(p2, "can't change powers during a match"), "the challenger can't switch loadout mid-match")
	testing.expect(t, gtest_chat_text_has(p1, "can't change powers during a match"), "the champion can't switch loadout mid-match")
	gtest_ssf3_action(p5, .Select_Fighter, .Ken)
	gtest_pump(sv, live[:], 6)
	testing.expect(t, gtest_chat_text_has(p5, "Choose your powers when you join SSF3."), "a spectator can't pick powers")
	// Input is accepted only from the two fighters.
	gtest_ssf3_input(p1, net.SSF3_INPUT_RIGHT, 0)
	gtest_ssf3_input(p2, net.SSF3_INPUT_LEFT, net.SSF3_INPUT_BLOCK)
	gtest_ssf3_input(p3, net.SSF3_INPUT_RIGHT, net.SSF3_INPUT_LIGHT)
	gtest_pump(sv, live[:], 3)
	testing.expect_value(t, sv.gather.ssf3.fighters[0].input.dir, net.SSF3_INPUT_RIGHT)
	testing.expect_value(t, sv.gather.ssf3.fighters[1].input.dir, net.SSF3_INPUT_LEFT)
	testing.expect_value(t, sv.gather.ssf3.fighters[1].input.buttons, net.SSF3_INPUT_BLOCK)

	// Run out the Countdown: Fighting starts with the full 60-second clock.
	testing.expect(t, ssf3_skip_to(sv, live[:], .Fighting), "the Countdown ends in Fighting")
	testing.expect_value(t, sv.gather.ssf3.timer, u16(SSF3_ROUND_SECONDS * game.TICK_RATE))
	_, dm_playing_while_fighting := sv.game.round.phase.(game.Playing)
	testing.expect(t, dm_playing_while_fighting, "the deathmatch plays alongside the SSF3 Fighting round")
	// Clear held inputs and let the match finish: champion takes rounds 1 and 2 by KO.
	gtest_ssf3_input(p1, 0, 0)
	gtest_ssf3_input(p2, 0, 0)
	gtest_pump(sv, live[:], 3)
	sv.gather.ssf3.fighters[1].health = 0
	gtest_pump(sv, live[:], 3)
	testing.expect_value(t, sv.gather.ssf3.phase, net.SSF3_Phase.Round_End)
	testing.expect_value(t, sv.gather.ssf3.champion_rounds, u8(1))
	testing.expect(t, ssf3_skip_to(sv, live[:], .Countdown), "Round_End returns to Countdown for round 2")
	testing.expect_value(t, sv.gather.ssf3.round, 2)
	testing.expect(t, ssf3_skip_to(sv, live[:], .Fighting), "round 2 starts Fighting")
	sv.gather.ssf3.fighters[1].health = 0
	gtest_pump(sv, live[:], 3)
	testing.expect_value(t, sv.gather.ssf3.phase, net.SSF3_Phase.Round_End)
	testing.expect_value(t, sv.gather.ssf3.champion_rounds, u8(2))
	testing.expect(t, ssf3_skip_to(sv, live[:], .Match_End), "the second round win ends the match")

	// Match_End: the champion stays, the loser is out, the result and MMR reach everyone.
	gtest_pump(sv, live[:], 6)
	testing.expect_value(t, sv.gather.ssf3.winner_slot, u8(p1.slot))
	testing.expect_value(t, sv.gather.ssf3.champion.slot, u8(p1.slot))
	testing.expect_value(t, sv.gather.ssf3.challenger.slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, utils.short_string_text(&sv.gather.ssf3.winner_name), "P1")
	testing.expect_value(t, utils.short_string_text(&sv.gather.ssf3.loser_name), "P2")
	testing.expect_value(t, sv.gather.ssf3.winner_fighter, net.SSF3_Fighter.Ryu)
	testing.expect_value(t, sv.gather.ssf3.loser_fighter, net.SSF3_Fighter.Ken)
	testing.expect_value(t, sv.gather.ssf3.winner_mmr, u32(1016)) // 1000 + 32*(1-0.5)
	testing.expect_value(t, sv.gather.ssf3.loser_mmr, u32(984))
	testing.expect_value(t, sv.gather.ssf3.winner_gain, i32(16))
	for c in live {
		testing.expectf(t, c.ssf3_state.phase == .Match_End && c.ssf3_state.winner_slot == u8(p1.slot), "%s saw the Match_End result", c.name)
		testing.expect_value(t, c.ssf3_state.winner_mmr, u32(1016))
		testing.expect_value(t, c.ssf3_state.loser_mmr, u32(984))
		testing.expect_value(t, c.ssf3_state.winner_gain, i32(16))
		testing.expect_value(t, utils.short_string_text(&c.ssf3_state.winner_name), "P1")
		testing.expect_value(t, utils.short_string_text(&c.ssf3_state.loser_name), "P2")
		testing.expect(t, c.ssf3_frame.phase == .Match_End, "frames continue through Match_End")
	}
	// The database has both rating rows (games/wins/losses) and the match row.
	w_mmr, _, w_mmr_ok := gtest_scalar(&sv.gather.db, "SELECT mmr FROM ssf3_ratings WHERE account_id = ?", []i64{ids[0]})
	testing.expect(t, w_mmr_ok)
	testing.expect_value(t, w_mmr, i64(1016))
	w_rec, _, w_rec_ok := gtest_scalar(&sv.gather.db, "SELECT games * 1000000 + wins * 1000 + losses FROM ssf3_ratings WHERE account_id = ?", []i64{ids[0]})
	testing.expect(t, w_rec_ok)
	testing.expect_value(t, w_rec, i64(1001000)) // games 1, wins 1, losses 0
	l_mmr, _, l_mmr_ok := gtest_scalar(&sv.gather.db, "SELECT mmr FROM ssf3_ratings WHERE account_id = ?", []i64{ids[1]})
	testing.expect(t, l_mmr_ok)
	testing.expect_value(t, l_mmr, i64(984))
	l_rec, _, l_rec_ok := gtest_scalar(&sv.gather.db, "SELECT games * 1000000 + wins * 1000 + losses FROM ssf3_ratings WHERE account_id = ?", []i64{ids[1]})
	testing.expect(t, l_rec_ok)
	testing.expect_value(t, l_rec, i64(1000001)) // games 1, wins 0, losses 1
	match_count, _, match_count_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM ssf3_matches", nil)
	testing.expect(t, match_count_ok)
	testing.expect_value(t, match_count, i64(1))
	row_w, _, row_w_ok := gtest_scalar(&sv.gather.db, "SELECT winner_account_id FROM ssf3_matches", nil)
	testing.expect(t, row_w_ok)
	testing.expect_value(t, row_w, ids[0])
	row_l, _, row_l_ok := gtest_scalar(&sv.gather.db, "SELECT loser_account_id FROM ssf3_matches", nil)
	testing.expect(t, row_l_ok)
	testing.expect_value(t, row_l, ids[1])
	_, row_wf, row_wf_ok := gtest_scalar(&sv.gather.db, "SELECT winner_fighter FROM ssf3_matches", nil)
	testing.expect(t, row_wf_ok)
	testing.expect_value(t, row_wf, "Ryu")
	_, row_lf, row_lf_ok := gtest_scalar(&sv.gather.db, "SELECT loser_fighter FROM ssf3_matches", nil)
	testing.expect(t, row_lf_ok)
	testing.expect_value(t, row_lf, "Ken")
	row_rounds, _, row_rounds_ok := gtest_scalar(&sv.gather.db, "SELECT winner_rounds * 100 + loser_rounds FROM ssf3_matches", nil)
	testing.expect(t, row_rounds_ok)
	testing.expect_value(t, row_rounds, i64(200)) // 2-0
	row_mmr, _, row_mmr_ok := gtest_scalar(&sv.gather.db, "SELECT winner_mmr_before * 1000000 + winner_mmr_after * 1000 + (loser_mmr_before - 1000) FROM ssf3_matches", nil)
	testing.expect(t, row_mmr_ok)
	testing.expect_value(t, row_mmr, i64(1000 * 1000000 + 1016 * 1000 + 0))
	row_lmmr, _, row_lmmr_ok := gtest_scalar(&sv.gather.db, "SELECT loser_mmr_after FROM ssf3_matches", nil)
	testing.expect(t, row_lmmr_ok)
	testing.expect_value(t, row_lmmr, i64(984))
	row_ended, _, row_ended_ok := gtest_scalar(&sv.gather.db, "SELECT ended_at FROM ssf3_matches", nil)
	testing.expect(t, row_ended_ok)
	testing.expect(t, row_ended > 0, "the match row has an ended_at")

	// The loser may rejoin the queue during Match_End; the champion may change fighter.
	gtest_ssf3_action(p2, .Join, .Ryu)
	gtest_pump(sv, live[:], 6)
	testing.expect_value(t, sv.gather.ssf3.queue_count, 3)
	testing.expect_value(t, sv.gather.ssf3.queue[2].slot, u8(p2.slot))
	gtest_ssf3_action(p1, .Select_Fighter, .Blanka)
	gtest_pump(sv, live[:], 6)
	testing.expect_value(t, sv.gather.ssf3.champion.fighter, net.SSF3_Fighter.Blanka)

	// Match_End ends: the champion stays (with the new fighter), P3 is the next challenger
	// (with the fighter picked while queued), and the queue is P4 then the rejoined P2.
	testing.expect(t, ssf3_skip_to(sv, live[:], .Countdown), "Match_End starts the next match")
	testing.expect_value(t, sv.gather.ssf3.champion.slot, u8(p1.slot))
	testing.expect_value(t, sv.gather.ssf3.champion.fighter, net.SSF3_Fighter.Blanka)
	testing.expect_value(t, sv.gather.ssf3.challenger.slot, u8(p3.slot))
	testing.expect_value(t, sv.gather.ssf3.challenger.fighter, net.SSF3_Fighter.Dhalsim)
	testing.expect_value(t, sv.gather.ssf3.queue_count, 2)
	testing.expect_value(t, sv.gather.ssf3.queue[0].slot, u8(p4.slot))
	testing.expect_value(t, sv.gather.ssf3.queue[1].slot, u8(p2.slot))
	testing.expect_value(t, sv.gather.ssf3.winner_slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, sv.gather.ssf3.winner_name.length, u8(0))
	testing.expect_value(t, sv.gather.ssf3.winner_mmr, u32(0))
	testing.expect_value(t, sv.gather.ssf3.champion_rounds, u8(0))
	testing.expect_value(t, sv.gather.ssf3.challenger_rounds, u8(0))
	gtest_pump(sv, live[:], 4)
	testing.expect(t, p5.ssf3_frame.phase == .Countdown, "frames show the next match's Countdown")
	testing.expect_value(t, p5.ssf3_frame.fighters[0].character, net.SSF3_Fighter.Blanka)
	testing.expect_value(t, p5.ssf3_frame.fighters[1].character, net.SSF3_Fighter.Dhalsim)
}

// Forfeits count for rating, champion promotion, the deathmatch staying untouched when
// SSF3 empties, and a gather starting cancelling an unfinished SSF3 with no rating.
@(test)
ssf3_forfeit_promotion_cancel :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_ssf3_forfeit_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	names := [7]string{"P1", "P2", "P3", "P4", "P5", "P6", "P7"}
	tokens := [7]string{"sf1", "sf2", "sf3", "sf4", "sf5", "sf6", "sf7"}
	ids: [7]i64
	for i in 0 ..< 7 {
		ids[i] = gtest_seed_account(&db, names[i], tokens[i], 1000, now)
		testing.expectf(t, ids[i] != 0, "seed %s", names[i])
	}
	gather_db_close(&db)

	config: res.Server_Config
	sv := gtest_start_gather(t, &config, SSF3_TEST_PORT_2, db_path)
	defer free(sv)
	defer server_destroy(sv)

	clients: [7]^GTest_Client
	for i in 0 ..< 7 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], SSF3_TEST_PORT_2), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([dynamic]^GTest_Client)
	defer delete(live)
	for c in clients do append(&live, c)
	testing.expect(t, ssf3_clients_ready(sv, live[:]), "all seven connected")
	p1, p2, p3, p4, p5, p6 := clients[0], clients[1], clients[2], clients[3], clients[4], clients[5]
	p7 := clients[6]

	// P1 champion, P2 challenger, P3 queued; run to Fighting and let the champion take
	// round 1, then P2 disconnects in round 2: P1 wins by forfeit, with rating.
	gtest_ssf3_action(p1, .Join, .Ryu)
	gtest_pump(sv, live[:], 6)
	gtest_ssf3_action(p2, .Join, .Ken)
	testing.expect(t, ssf3_wait_phase(sv, live[:], .Countdown, 60), "P2 becomes the challenger")
	gtest_ssf3_action(p3, .Join, .Blanka)
	gtest_pump(sv, live[:], 6)
	testing.expect(t, ssf3_skip_to(sv, live[:], .Fighting), "Fighting starts")
	sv.gather.ssf3.fighters[1].health = 0
	gtest_pump(sv, live[:], 3)
	testing.expect_value(t, sv.gather.ssf3.phase, net.SSF3_Phase.Round_End)
	testing.expect_value(t, sv.gather.ssf3.champion_rounds, u8(1))
	testing.expect(t, ssf3_skip_to(sv, live[:], .Countdown), "round 2 countdown")
	testing.expect(t, ssf3_skip_to(sv, live[:], .Fighting), "round 2 fighting")
	p2_slot := p2.slot
	net.net_close(&p2.link)
	testing.expect(t, ssf3_wait_phase(sv, live[:], .Match_End, 60), "the challenger leaving forfeits the match")
	testing.expect(t, !sv.players[p2_slot].joined, "P2 left the server")
	testing.expect_value(t, sv.gather.ssf3.winner_slot, u8(p1.slot))
	testing.expect_value(t, utils.short_string_text(&sv.gather.ssf3.winner_name), "P1")
	testing.expect_value(t, utils.short_string_text(&sv.gather.ssf3.loser_name), "P2")
	testing.expect_value(t, sv.gather.ssf3.winner_mmr, u32(1016))
	testing.expect_value(t, sv.gather.ssf3.loser_mmr, u32(984))
	testing.expect_value(t, sv.gather.ssf3.winner_gain, i32(16))
	testing.expect_value(t, sv.gather.ssf3.champion.slot, u8(p1.slot))
	testing.expect_value(t, sv.gather.ssf3.challenger.slot, u8(SSF3_NO_SLOT))
	forfeit_matches, _, fm_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM ssf3_matches WHERE winner_rounds = 1 AND loser_rounds = 0", nil)
	testing.expect(t, fm_ok)
	testing.expect_value(t, forfeit_matches, i64(1))
	p2_mmr, _, p2_mmr_ok := gtest_scalar(&sv.gather.db, "SELECT mmr FROM ssf3_ratings WHERE account_id = ?", []i64{ids[1]})
	testing.expect(t, p2_mmr_ok)
	testing.expect_value(t, p2_mmr, i64(984))

	// The champion leaves during Match_End: P3 is promoted from the queue and waits alone.
	gtest_pump(sv, live[:], 3)
	gtest_ssf3_action(p1, .Leave)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.ssf3.phase, net.SSF3_Phase.Waiting)
	testing.expect_value(t, sv.gather.ssf3.champion.slot, u8(p3.slot))
	testing.expect_value(t, utils.short_string_text(&sv.gather.ssf3.champion.name), "P3")
	testing.expect_value(t, sv.gather.ssf3.challenger.slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, sv.gather.ssf3.queue_count, 0)
	testing.expect_value(t, sv.gather.ssf3.winner_slot, u8(SSF3_NO_SLOT))
	matches_after_promote, _, map_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM ssf3_matches", nil)
	testing.expect(t, map_ok)
	testing.expect_value(t, matches_after_promote, i64(1)) // no rating for the abandoned result

	// P3 (the last participant) leaves: SSF3 goes inactive; the idle deathmatch round was
	// never stopped and stays paused with nobody in it.
	gtest_ssf3_action(p3, .Leave)
	for _ in 0 ..< 30 {
		gtest_pump(sv, live[:], 1)
		if !sv.gather.ssf3.active do break
	}
	testing.expect(t, !sv.gather.ssf3.active, "SSF3 is inactive with nobody left")
	testing.expect_value(t, sv.gather.ssf3.phase, net.SSF3_Phase.Inactive)
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Idle)
	testing.expect(t, server_paused(sv), "the idle deathmatch round stays paused with nobody in")
	_, dm_paused := sv.game.round.phase.(game.Paused)
	testing.expect(t, dm_paused, "the idle round is still the paused deathmatch")
	gtest_pump(sv, live[:], 8)
	testing.expect(t, p4.ssf3_state.phase == .Inactive && !p4.ssf3_state.active, "clients saw SSF3 inactive")
	// Deathmatch joins work again.
	gtest_action(p4, .Join_Deathmatch, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect(t, sv.players[p4.slot].dm_joined, "deathmatch joins work after SSF3 ends")
	// Joining SSF3 again drops only the joiner's DM place; the deathmatch round stays
	// paused and is not cancelled.
	gtest_ssf3_action(p4, .Join, .Ryu)
	for _ in 0 ..< 40 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.ssf3.active do break
	}
	testing.expect(t, sv.gather.ssf3.active, "SSF3 activates again")
	testing.expect(t, !sv.players[p4.slot].dm_joined, "the SSF3 joiner's own deathmatch state is dropped")
	testing.expect_value(t, ssf3_test_dm_count(sv), 0)
	testing.expect(t, sv.pause_dm && sv.pause_owner == nil, "the deathmatch waits paused for players")
	_, dm_still_paused := sv.game.round.phase.(game.Paused)
	testing.expect(t, dm_still_paused, "the deathmatch round was not stopped by SSF3")
	gtest_ssf3_action(p5, .Join, .Ken)
	testing.expect(t, ssf3_wait_phase(sv, live[:], .Countdown, 60), "P5 becomes challenger")
	gtest_ssf3_action(p6, .Join, .Blanka)
	gtest_pump(sv, live[:], 6)
	testing.expect_value(t, sv.gather.ssf3.queue_count, 1)

	// Six online players queue the public gather while SSF3 is mid-match: the gather
	// starts, cancels SSF3 with no rating for the unfinished match, and resets it.
	match_rows_before, _, mrb_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM ssf3_matches", nil)
	testing.expect(t, mrb_ok)
	for c in ([6]^GTest_Client{p1, p3, p4, p5, p6, p7}) do gtest_action(c, .Join_Queue, 0)
	for _ in 0 ..< 120 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.active do break
	}
	testing.expect(t, sv.gather.active, "the public queue starts the gather")
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Vote)
	testing.expect(t, !sv.gather.ssf3.active, "the gather start cancels SSF3")
	testing.expect_value(t, sv.gather.ssf3.phase, net.SSF3_Phase.Inactive)
	testing.expect_value(t, sv.gather.ssf3.champion.slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, sv.gather.ssf3.queue_count, 0)
	match_rows_after, _, mra_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM ssf3_matches", nil)
	testing.expect(t, mra_ok)
	testing.expect_value(t, match_rows_after, match_rows_before) // no rating for the cancelled match
	gtest_pump(sv, live[:], 10)
	testing.expect(t, p5.ssf3_state.phase == .Inactive && !p5.ssf3_state.active, "clients saw SSF3 cancelled by the gather")
}

// Solo practice over real sockets and the database: `.Practice` from inactive leaves the
// practicing player's deathmatch place (same path as `.Join`) while the round stays alive for others, the state/frame wire carries the practice
// flag and Training Dummy, non-champions are refused, live fighter switching works,
// champion leave ends practice with no dummy result, and a real `.Join` ends practice and
// starts a normal rated match. The rating/match tables stay empty throughout.
@(test)
ssf3_practice_wire_and_db :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_ssf3_practice_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	names := [2]string{"P1", "P2"}
	tokens := [2]string{"pr1", "pr2"}
	for i in 0 ..< 2 {
		testing.expectf(t, gtest_seed_account(&db, names[i], tokens[i], 1000, now) != 0, "seed %s", names[i])
	}
	gather_db_close(&db)

	config: res.Server_Config
	sv := gtest_start_gather(t, &config, SSF3_TEST_PORT_3, db_path)
	defer free(sv)
	defer server_destroy(sv)

	clients: [2]^GTest_Client
	for i in 0 ..< 2 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], SSF3_TEST_PORT_3), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([dynamic]^GTest_Client)
	defer delete(live)
	for c in clients do append(&live, c)
	testing.expect(t, ssf3_clients_ready(sv, live[:]), "both connected")
	p1, p2 := clients[0], clients[1]

	// Both in the idle deathmatch first; P1's practice leaves only P1's deathmatch place
	// while P2 stays in the paused deathmatch.
	gtest_action(p1, .Join_Deathmatch, 0)
	gtest_action(p2, .Join_Deathmatch, 0)
	for _ in 0 ..< 60 {
		gtest_pump(sv, live[:], 1)
		if !server_paused(sv) do break
	}
	testing.expect(t, !server_paused(sv), "the idle deathmatch plays")
	testing.expect(t, sv.players[p1.slot].dm_joined && sv.players[p2.slot].dm_joined, "both are in the deathmatch")

	// P1's .Practice from inactive joins as champion and starts practice while the DM
	// round stays alive for P2.
	gtest_ssf3_action(p1, .Practice, .Ryu)
	for _ in 0 ..< 60 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.ssf3.practice do break
	}
	testing.expect(t, sv.gather.ssf3.active && sv.gather.ssf3.practice, "P1's .Practice starts solo practice")
	testing.expect_value(t, sv.gather.ssf3.phase, net.SSF3_Phase.Countdown)
	testing.expect_value(t, sv.gather.ssf3.champion.slot, u8(p1.slot))
	testing.expect_value(t, sv.gather.ssf3.champion.fighter, net.SSF3_Fighter.Ryu)
	testing.expect_value(t, sv.gather.ssf3.challenger.slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, utils.short_string_text(&sv.gather.ssf3.challenger.name), SSF3_DUMMY_NAME)
	testing.expect_value(t, sv.gather.ssf3.champion_rounds, u8(0))
	testing.expect_value(t, sv.gather.ssf3.challenger_rounds, u8(0))
	testing.expect_value(t, sv.gather.ssf3.winner_slot, u8(SSF3_NO_SLOT))
	testing.expect(t, !sv.players[p1.slot].dm_joined && sv.players[p2.slot].dm_joined, "only the practicing player left the deathmatch")
	testing.expect(t, sv.gather.dm_recorded == false, "the deathmatch round has not been saved")
	_, dm_ended := sv.game.round.phase.(game.Ended)
	testing.expect(t, !dm_ended, "the idle deathmatch round was not stopped")
	testing.expect(t, server_paused(sv), "the deathmatch waits paused with one player left")
	dm_rounds, _, dm_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM deathmatch_rounds", nil)
	testing.expect(t, dm_ok)
	testing.expect_value(t, dm_rounds, i64(0))

	// Wire round-trip: state.practice, the Training Dummy challenger and frames reach everyone.
	gtest_pump(sv, live[:], 8)
	for c in live {
		testing.expectf(t, c.ssf3_state.active && c.ssf3_state.practice, "%s sees practice active", c.name)
		testing.expect_value(t, c.ssf3_state.phase, net.SSF3_Phase.Countdown)
		testing.expect_value(t, c.ssf3_state.champion.slot, u8(p1.slot))
		testing.expect_value(t, c.ssf3_state.challenger.slot, u8(SSF3_NO_SLOT))
		testing.expect_value(t, c.ssf3_state.challenger.fighter, net.SSF3_Fighter.Ryu)
		testing.expect_value(t, utils.short_string_text(&c.ssf3_state.challenger.name), "Training Dummy")
		testing.expect(t, c.has_ssf3_frame && c.ssf3_frame.phase == .Countdown, "%s gets practice frames", c.name)
		testing.expect_value(t, c.ssf3_frame.fighters[0].slot, u8(p1.slot))
		testing.expect_value(t, c.ssf3_frame.fighters[1].slot, u8(SSF3_NO_SLOT))
		testing.expect_value(t, c.ssf3_frame.fighters[1].character, net.SSF3_Fighter.Ryu)
		testing.expect_value(t, c.ssf3_frame.fighters[1].state, net.SSF3_Fighter_State.Idle)
	}

	// Champion Select_Fighter during practice works over the wire; the frames follow.
	gtest_ssf3_action(p1, .Select_Fighter, .Blanka)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.ssf3.champion.fighter, net.SSF3_Fighter.Blanka)
	testing.expect_value(t, sv.gather.ssf3.fighters[0].character, net.SSF3_Fighter.Blanka)
	for c in live {
		testing.expectf(t, c.ssf3_state.practice && c.ssf3_state.champion.fighter == .Blanka, "%s sees the practice fighter switch", c.name)
		testing.expect_value(t, c.ssf3_frame.phase, net.SSF3_Phase.Countdown)
		testing.expect_value(t, c.ssf3_frame.fighters[0].character, net.SSF3_Fighter.Blanka)
		testing.expect_value(t, c.ssf3_frame.fighters[1].slot, u8(SSF3_NO_SLOT))
		testing.expect_value(t, c.ssf3_frame.fighters[1].character, net.SSF3_Fighter.Ryu)
	}

	// P2 is a spectator, not the champion: .Practice is refused, input is ignored and the
	// dummy stays idle.
	gtest_ssf3_action(p2, .Practice, .Ken)
	gtest_ssf3_input(p2, net.SSF3_INPUT_RIGHT, net.SSF3_INPUT_LIGHT)
	gtest_pump(sv, live[:], 8)
	testing.expect(t, sv.gather.ssf3.practice && sv.gather.ssf3.phase == .Countdown && sv.gather.ssf3.champion.slot == u8(p1.slot), "a non-champion can't toggle practice")
	testing.expect(t, gtest_chat_text_has(p2, "Practice is unavailable"), "the non-champion is told practice is unavailable")
	testing.expect_value(t, sv.gather.ssf3.fighters[1].x, SSF3_START_X_1)
	testing.expect_value(t, sv.gather.ssf3.fighters[1].health, i32(100))
	testing.expect_value(t, sv.gather.ssf3.fighters[1].state, net.SSF3_Fighter_State.Idle)
	testing.expect_value(t, sv.gather.ssf3.fighters[1].attack, net.SSF3_Attack.None)
	testing.expect_value(t, sv.gather.ssf3.fighters[1].input.dir, u8(0))
	testing.expect_value(t, sv.gather.ssf3.fighters[1].input.buttons, u8(0))

	// No rating or match rows from practice, ever.
	matches, _, m_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM ssf3_matches", nil)
	testing.expect(t, m_ok)
	testing.expect_value(t, matches, i64(0))
	ratings, _, r_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM ssf3_ratings", nil)
	testing.expect(t, r_ok)
	testing.expect_value(t, ratings, i64(0))

	// Countdown -> Fighting: the practice clock stays full.
	sv.gather.ssf3.timer = 1
	for _ in 0 ..< 20 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.ssf3.phase == .Fighting do break
	}
	testing.expect_value(t, sv.gather.ssf3.phase, net.SSF3_Phase.Fighting)
	testing.expect(t, sv.gather.ssf3.practice, "practice continues into Fighting")
	testing.expect_value(t, sv.gather.ssf3.timer, u16(SSF3_ROUND_SECONDS * game.TICK_RATE))
	gtest_pump(sv, live[:], 8)
	for c in live {
		testing.expectf(t, c.ssf3_state.practice && c.ssf3_state.phase == .Fighting, "%s sees practice Fighting", c.name)
		testing.expect_value(t, c.ssf3_frame.timer_ticks, u16(SSF3_ROUND_SECONDS * game.TICK_RATE))
		testing.expect_value(t, c.ssf3_frame.fighters[1].slot, u8(SSF3_NO_SLOT))
	}
	matches, _, m_ok = gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM ssf3_matches", nil)
	testing.expect(t, m_ok)
	testing.expect_value(t, matches, i64(0))
	ratings, _, r_ok = gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM ssf3_ratings", nil)
	testing.expect(t, r_ok)
	testing.expect_value(t, ratings, i64(0))

	// Champion .Leave during practice leaves SSF3 normally: no dummy forfeit/result/rating.
	gtest_ssf3_action(p1, .Leave, .Ryu)
	for _ in 0 ..< 60 {
		gtest_pump(sv, live[:], 1)
		if !sv.gather.ssf3.active do break
	}
	testing.expect(t, !sv.gather.ssf3.active, "champion leave ends practice and SSF3")
	testing.expect_value(t, sv.gather.ssf3.phase, net.SSF3_Phase.Inactive)
	testing.expect_value(t, sv.gather.ssf3.practice, false)
	testing.expect_value(t, sv.gather.ssf3.winner_slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, sv.gather.ssf3.winner_name.length, u8(0))
	testing.expect_value(t, sv.gather.ssf3.loser_name.length, u8(0))
	testing.expect_value(t, sv.gather.ssf3.champion_rounds, u8(0))
	testing.expect_value(t, sv.gather.ssf3.challenger_rounds, u8(0))
	gtest_pump(sv, live[:], 8)
	for c in live {
		testing.expectf(t, !c.ssf3_state.active && !c.ssf3_state.practice, "%s sees practice ended with SSF3", c.name)
	}
	matches, _, m_ok = gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM ssf3_matches", nil)
	testing.expect(t, m_ok)
	testing.expect_value(t, matches, i64(0))
	ratings, _, r_ok = gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM ssf3_ratings", nil)
	testing.expect(t, r_ok)
	testing.expect_value(t, ratings, i64(0))

	// P1 starts practice again from the idle waiting room; a real P2 .Join ends practice
	// and starts a normal rated Countdown with P2 as the challenger.
	gtest_ssf3_action(p1, .Practice, .Ryu)
	for _ in 0 ..< 60 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.ssf3.practice do break
	}
	testing.expect(t, sv.gather.ssf3.practice && sv.gather.ssf3.champion.slot == u8(p1.slot), "practice restarts from idle")
	gtest_ssf3_action(p2, .Join, .Ken)
	for _ in 0 ..< 60 {
		gtest_pump(sv, live[:], 1)
		if !sv.gather.ssf3.practice && sv.gather.ssf3.phase == .Countdown && sv.gather.ssf3.challenger.slot == u8(p2.slot) do break
	}
	testing.expect(t, !sv.gather.ssf3.practice, "a real challenger ends practice")
	testing.expect_value(t, sv.gather.ssf3.phase, net.SSF3_Phase.Countdown)
	testing.expect_value(t, sv.gather.ssf3.champion.slot, u8(p1.slot))
	testing.expect_value(t, sv.gather.ssf3.challenger.slot, u8(p2.slot))
	testing.expect_value(t, sv.gather.ssf3.challenger.fighter, net.SSF3_Fighter.Ken)
	testing.expect_value(t, utils.short_string_text(&sv.gather.ssf3.challenger.name), "P2")
	testing.expect(t, sv.gather.ssf3.timer > 0 && sv.gather.ssf3.timer <= u16(SSF3_COUNTDOWN_TICKS), "the rated Countdown is running")
	gtest_pump(sv, live[:], 8)
	for c in live {
		testing.expectf(t, !c.ssf3_state.practice && c.ssf3_state.challenger.slot == u8(p2.slot), "%s sees the rated match", c.name)
		testing.expect_value(t, c.ssf3_frame.fighters[1].slot, u8(p2.slot))
		testing.expect_value(t, c.ssf3_frame.fighters[1].character, net.SSF3_Fighter.Ken)
	}
	// Practice is unavailable during the rated match; the match is still unrated rows.
	gtest_ssf3_action(p1, .Practice, .Ryu)
	gtest_pump(sv, live[:], 8)
	testing.expect(t, !sv.gather.ssf3.practice && sv.gather.ssf3.phase == .Countdown && sv.gather.ssf3.challenger.slot == u8(p2.slot), "practice is unavailable during a rated match")
	testing.expect(t, gtest_chat_text_has(p1, "Practice is unavailable"), "the champion is told practice is unavailable in a rated match")
	matches, _, m_ok = gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM ssf3_matches", nil)
	testing.expect(t, m_ok)
	testing.expect_value(t, matches, i64(0))
	ratings, _, r_ok = gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM ssf3_ratings", nil)
	testing.expect(t, r_ok)
	testing.expect_value(t, ratings, i64(0))
}

// Real Soldat jump/roll moves: side jumps in both directions (with the 4x side-jump
// vertical force), the crouch-run roll, and the jet with Up held adding no thrust.
@(test)
ssf3_sim_jet_jumps_rolls :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	s := &sv.gather.ssf3

	// Side jump right moves right and leaves the ground with Soldat's side-jump arc.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	before := s.fighters[0].x
	peak := f32(0)
	for k in 0 ..< 80 {
		ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_UP if k < 20 else 0, 0, 0, 0)
		peak = max(peak, s.fighters[0].y)
	}
	testing.expect(t, s.fighters[0].x > before + 20.0, "the side jump travels right")
	testing.expect(t, peak > 5.0, "the side jump leaves the ground")

	// Side jump left moves left.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	before = s.fighters[0].x
	for k in 0 ..< 80 {
		ssf3_test_step(sv, net.SSF3_INPUT_LEFT | net.SSF3_INPUT_UP if k < 20 else 0, 0, 0, 0)
	}
	testing.expect(t, s.fighters[0].x < before - 20.0, "the side jump travels left")

	// Run then S + direction: the roll triggers from Soldat's run animation.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	for _ in 0 ..< 25 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_DOWN, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Roll)
	testing.expect_value(t, s.fighters[0].legs, u8(res.Animation_Id.Roll))

	// A fresh jet press in the air with Up still held is not a cannonball (no flight).
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	for _ in 0 ..< 15 do ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	testing.expect(t, !s.fighters[0].grounded, "airborne before the jet press")
	for _ in 0 ..< 20 do ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect(t, !s.fighters[0].jetting && s.fighters[0].fuel == 0, "the jet has no fuel to thrust or flame")
}

// Air jet moves: the backflip (jet against a side jump) plays Soldat's Roll_Back
// animation and gets its speed burst; a fresh jet press without Up adds nothing.
@(test)
ssf3_sim_jet_air :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	s := &sv.gather.ssf3

	// Backflip: side jump right, then hold left + jump + jet while in Jump_Side.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	for _ in 0 ..< 30 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_UP, 0, 0, 0)
	testing.expect(t, !s.fighters[0].grounded, "airborne before the backflip")
	testing.expect_value(t, s.fighters[0].legs, u8(res.Animation_Id.Jump_Side))
	ssf3_test_step(sv, net.SSF3_INPUT_LEFT | net.SSF3_INPUT_UP, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect(t, s.fighters[0].legs == u8(res.Animation_Id.Roll_Back) || s.fighters[0].body_anim == u8(res.Animation_Id.Roll_Back),
		"the backflip plays Soldat's Roll_Back animation")
	testing.expect(t, s.fighters[0].jetting, "the backflip flames")
	testing.expect(t, ssf3_frame_of(sv).fighters[0].jetting, "the frame carries jetting=true for the backflip")
	fuel0 := s.fighters[0].fuel
	for _ in 0 ..< 5 do ssf3_test_step(sv, net.SSF3_INPUT_LEFT | net.SSF3_INPUT_UP, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect(t, s.fighters[0].legs == u8(res.Animation_Id.Roll_Back) || s.fighters[0].body_anim == u8(res.Animation_Id.Roll_Back),
		"holding the backflip keeps the animation")
	testing.expect(t, s.fighters[0].fuel <= fuel0, "the backflip does not burn extra jet fuel")

	// A fresh jet press without Up in the air adds no movement of its own and no flame.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	for _ in 0 ..< 15 do ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	for _ in 0 ..< 20 do ssf3_test_step(sv, 0, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect(t, s.fighters[0].fuel == 0, "the jet uses no fuel")
	testing.expect(t, !s.fighters[0].jetting && !ssf3_frame_of(sv).fighters[0].jetting, "no jet thrust or flame")
	testing.expect(t, abs(s.fighters[0].vx) < 0.5, "no custom air burst")
	for _ in 0 ..< 300 {
		ssf3_test_step(sv, 0, 0, 0, 0)
		if s.fighters[0].grounded do break
	}
	testing.expect(t, s.fighters[0].grounded, "the soldier lands")
}

// Real Soldat prone and no-fuel jet: X lies down, A/D crawls slowly, a fresh X gets up,
// an attack from prone combines with it, prone + jet has no fuel to glide, and practice's
// dummy stays idle.
@(test)
ssf3_sim_jet_prone_no_fuel :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	s := &sv.gather.ssf3

	// Prone toggle: X lays down, A/D crawls slowly, state/frame say Prone.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	ssf3_test_step(sv, 0, 0, 0, 0, net.SSF3_INPUT_PRONE)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Prone)
	testing.expect(t, s.fighters[0].grounded && s.fighters[0].y <= 0.01 && !s.fighters[0].jetting, "prone lies on the ground without jetting")
	prone_x := s.fighters[0].x
	for _ in 0 ..< 60 do ssf3_test_step(sv, net.SSF3_INPUT_LEFT, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Prone)
	testing.expect(t, s.fighters[0].x < prone_x - 3.0, "prone crawls left")
	testing.expect(t, abs(s.fighters[0].vx) < 1.0, "the crawl is slower than running")
	prone_frame := ssf3_frame_of(sv).fighters[0]
	testing.expect_value(t, prone_frame.state, net.SSF3_Fighter_State.Prone)
	testing.expect_value(t, prone_frame.jetting, false)

	// Fresh X while prone stands back up after the get-up animation.
	ssf3_test_step(sv, 0, 0, 0, 0)
	ssf3_test_step(sv, 0, 0, 0, 0, net.SSF3_INPUT_PRONE)
	for _ in 0 ..< 40 do ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect(t, s.fighters[0].state == .Idle && s.fighters[0].grounded, "the soldier gets back up")

	// An attack from prone cancels it into the standing attack.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	ssf3_test_step(sv, 0, 0, 0, 0, net.SSF3_INPUT_PRONE)
	for _ in 0 ..< 30 do ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Prone)
	ssf3_test_step(sv, 0, net.SSF3_INPUT_LIGHT, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Attack)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Light)
	testing.expect(t, s.fighters[0].grounded, "an attack from prone stands on the ground")

	// No fuel means no superman glide: prone + jet stays on the floor, unlit.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	ssf3_test_step(sv, 0, 0, 0, 0, net.SSF3_INPUT_PRONE)
	for _ in 0 ..< 40 do ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Prone)
	super_x := s.fighters[0].x
	for _ in 0 ..< 60 do ssf3_test_step(sv, 0, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Prone)
	testing.expect(t, !s.fighters[0].jetting && !ssf3_frame_of(sv).fighters[0].jetting, "prone + jet has no fuel to glide")
	testing.expect(t, s.fighters[0].fuel == 0 && ssf3_frame_of(sv).fighters[0].fuel == 0, "the frame carries the zero fuel")
	testing.expect(t, s.fighters[0].grounded && s.fighters[0].y <= 0.01, "the prone fighter stays on the floor")
	testing.expect(t, abs(s.fighters[0].x - super_x) < 3.0, "there is no glide movement without fuel")

	// Practice: the champion moves and jumps against the Training Dummy; the dummy stays
	// idle, untouched, and the practice clock stays full.
	ssf3_test_lobby(sv, 0, .Ryu)
	ssf3_practice_action(sv, 0, ssf3_primary_power_of(.Ryu), ssf3_secondary_power_of(.Ryu))
	s.timer = 1
	ssf3_tick(sv)
	testing.expect(t, s.practice && s.phase == .Fighting, "practice is fighting")
	dummy_x := s.fighters[1].x
	start_x := s.fighters[0].x
	for _ in 0 ..< 30 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	testing.expect(t, s.fighters[0].x > start_x + 20.0, "the champion moves in practice")
	for _ in 0 ..< 15 do ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	testing.expect(t, s.fighters[0].y > 0.0, "the champion jumps in practice")
	testing.expect(t, s.fighters[1].x == dummy_x && s.fighters[1].state == .Idle && s.fighters[1].health == 100 && !s.fighters[1].jetting, "the dummy stays idle and untouched")
	testing.expect(t, s.practice && s.phase == .Fighting && s.timer == u16(SSF3_ROUND_SECONDS * game.TICK_RATE), "practice keeps its full clock")
}

// Jet/prone input bits and the frame fields over real sockets: the extra byte reaches
// the core Soldat simulation, the no-fuel jet still triggers the backflip, and fuel and
// animation ids travel on the wire.
@(test)
ssf3_jet_wire_socket :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_ssf3_jet_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	names := [2]string{"P1", "P2"}
	tokens := [2]string{"jt1", "jt2"}
	for i in 0 ..< 2 {
		testing.expectf(t, gtest_seed_account(&db, names[i], tokens[i], 1000, now) != 0, "seed %s", names[i])
	}
	gather_db_close(&db)

	config: res.Server_Config
	sv := gtest_start_gather(t, &config, SSF3_TEST_PORT_4, db_path)
	defer free(sv)
	defer server_destroy(sv)

	clients: [2]^GTest_Client
	for i in 0 ..< 2 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], SSF3_TEST_PORT_4), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([dynamic]^GTest_Client)
	defer delete(live)
	for c in clients do append(&live, c)
	testing.expect(t, ssf3_clients_ready(sv, live[:]), "both connected")
	p1, p2 := clients[0], clients[1]

	gtest_ssf3_action(p1, .Join, .Ryu)
	for _ in 0 ..< 40 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.ssf3.active do break
	}
	gtest_ssf3_action(p2, .Join, .Ken)
	testing.expect(t, ssf3_wait_phase(sv, live[:], .Countdown, 60), "the match enters Countdown")
	sv.gather.ssf3.timer = 1
	testing.expect(t, ssf3_wait_phase(sv, live[:], .Fighting, 30), "the match enters Fighting")
	gtest_pump(sv, live[:], 6)

	// No fuel: holding jet on the ground cannot lift off; the frame carries fuel 0.
	f := &sv.gather.ssf3.fighters[0]
	testing.expect_value(t, f.fuel, u8(0))
	gtest_ssf3_input(p1, 0, 0, net.SSF3_INPUT_JET)
	gtest_pump(sv, live[:], 12)
	testing.expect(t, f.grounded && !f.jetting && f.fuel == 0, "jet on the ground cannot fly with no fuel")
	testing.expect_value(t, p1.ssf3_frame.fighters[0].fuel, u8(0))
	testing.expect_value(t, p1.ssf3_frame.fighters[0].jetting, false)
	gtest_ssf3_input(p1, 0, 0, 0)
	gtest_pump(sv, live[:], 2)

	// Hold W for the jump wind-up; the fighter leaves the ground and the frame carries
	// real Soldat legs animation ids and frames.
	gtest_ssf3_input(p1, net.SSF3_INPUT_UP)
	gtest_pump(sv, live[:], 16)
	testing.expect(t, !f.grounded && f.y > 0.0, "the jump leaves the ground")
	testing.expect(t, p1.ssf3_frame.fighters[0].legs <= u8(res.Animation_Id.Yeah), "the client frame carries a Soldat legs animation")
	testing.expect(t, p1.ssf3_frame.fighters[0].legs_frame > 0, "the client frame carries a legs animation frame")
	gtest_ssf3_input(p1, 0)
	gtest_pump(sv, live[:], 2)
	for _ in 0 ..< 300 {
		gtest_pump(sv, live[:], 1)
		if f.grounded do break
	}
	testing.expect(t, f.grounded, "the soldier lands")
	gtest_pump(sv, live[:], 3)

	// The extra jet bit still reaches the simulation as the no-fuel movement trigger:
	// side jump right, then jet + left + up plays Soldat's Roll_Back backflip and flames.
	gtest_ssf3_input(p1, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_UP)
	gtest_pump(sv, live[:], 30)
	testing.expect(t, !f.grounded && f.legs == u8(res.Animation_Id.Jump_Side), "airborne in a side jump")
	gtest_ssf3_input(p1, net.SSF3_INPUT_LEFT | net.SSF3_INPUT_UP, 0, net.SSF3_INPUT_JET)
	gtest_pump(sv, live[:], 2)
	testing.expect(t, f.legs == u8(res.Animation_Id.Roll_Back) || f.body_anim == u8(res.Animation_Id.Roll_Back), "the jet extra bit triggers the backflip")
	testing.expect(t, f.jetting, "the backflip animation flames")
	testing.expect(t, ssf3_frame_of(sv).fighters[0].jetting, "the server frame says jetting for the backflip")
	gtest_pump(sv, live[:], 2)
	for c in live {
		testing.expect(t, c.ssf3_frame.fighters[0].jetting, "the client frame sees the backflip flame")
		testing.expect_value(t, c.ssf3_frame.fighters[0].fuel, u8(0))
		testing.expect(t, c.ssf3_frame.fighters[0].legs == u8(res.Animation_Id.Roll_Back) || c.ssf3_frame.fighters[0].body == u8(res.Animation_Id.Roll_Back),
			"the client frame carries the Roll_Back animation")
	}

	// Release and land, then prone via the extra bit; prone + jet stays on the floor (no fuel).
	gtest_ssf3_input(p1, 0, 0, 0)
	for _ in 0 ..< 300 {
		gtest_pump(sv, live[:], 1)
		if f.grounded && f.state == .Idle do break
	}
	testing.expect(t, f.grounded, "the backflip lands")
	gtest_pump(sv, live[:], 3)
	gtest_ssf3_input(p1, 0, 0, net.SSF3_INPUT_PRONE)
	gtest_pump(sv, live[:], 3)
	testing.expect_value(t, f.state, net.SSF3_Fighter_State.Prone)
	testing.expect(t, !f.jetting, "lying down without jet is not jetting")
	testing.expect_value(t, p1.ssf3_frame.fighters[0].state, net.SSF3_Fighter_State.Prone)
	testing.expect_value(t, p1.ssf3_frame.fighters[0].jetting, false)
	gtest_ssf3_input(p1, 0, 0, net.SSF3_INPUT_PRONE | net.SSF3_INPUT_JET)
	gtest_pump(sv, live[:], 12)
	testing.expect(t, f.state == .Prone && f.grounded && !f.jetting, "prone + jet has no fuel to glide")
	testing.expect(t, p1.ssf3_frame.fighters[0].state == .Prone && !p1.ssf3_frame.fighters[0].jetting, "the client sees Prone without a glide flame")
	testing.expect(t, p2.ssf3_frame.fighters[0].state == .Prone && !p2.ssf3_frame.fighters[0].jetting, "the spectator sees Prone without a glide flame")
	testing.expect_value(t, p2.ssf3_frame.fighters[0].fuel, u8(0))
	testing.expect(t, p2.ssf3_frame.fighters[1].state == .Idle && !p2.ssf3_frame.fighters[1].jetting, "the idle opponent is untouched")
}

// Gather players show their clan tag plus a space plus their account name; the tag may
// hold special characters and spaces, and an account without a clan keeps its username.
@(test)
ssf3_gather_clan_tag_name :: proc(t: ^testing.T) {
	dir, _, db, db_ok := gtest_temp_db(t, "soldatreloaded_clan_name_test")
	if !db_ok do return
	defer os.remove_all(dir)
	defer gather_db_close(&db)
	now := i64(time.to_unix_seconds(time.now()))

	tag1 := "NT \\"
	id1 := gtest_seed_account(&db, "Soldier", "tok1", 1000, now)
	testing.expect(t, id1 != 0)
	_, ok1 := gtest_seed_clan(&db, "Night Team", tag1, id1, []i64{id1}, now)
	testing.expect(t, ok1)
	a1, a1_ok := gather_db_authenticate(&db, "tok1")
	testing.expect(t, a1_ok && a1.clan_tag == tag1 && a1.username == "Soldier")
	testing.expect_value(t, gather_display_name(a1), "NT \\ Soldier")

	tag2 := "> K <"
	id2 := gtest_seed_account(&db, "Fighter", "tok2", 1000, now)
	testing.expect(t, id2 != 0)
	_, ok2 := gtest_seed_clan(&db, "Angle Clan", tag2, id2, []i64{id2}, now)
	testing.expect(t, ok2)
	a2, a2_ok := gather_db_authenticate(&db, "tok2")
	testing.expect(t, a2_ok && a2.clan_tag == tag2)
	testing.expect_value(t, gather_display_name(a2), "> K < Fighter")

	id3 := gtest_seed_account(&db, "Solo", "tok3", 1000, now)
	testing.expect(t, id3 != 0)
	a3, a3_ok := gather_db_authenticate(&db, "tok3")
	testing.expect(t, a3_ok && a3.clan_tag == "" && gather_display_name(a3) == "Solo")
}


// SSF3 and the deathmatch run side by side: two players stay in the deathmatch while two
// others fight in SSF3, both rounds play at once, and the deathmatch still times out,
// writes its statistics and rotates to a new map while the SSF3 round is in progress.
@(test)
ssf3_and_deathmatch_concurrent_round_rotation :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_ssf3_concurrent_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	names := [4]string{"P1", "P2", "P3", "P4"}
	tokens := [4]string{"cc1", "cc2", "cc3", "cc4"}
	for i in 0 ..< 4 {
		testing.expectf(t, gtest_seed_account(&db, names[i], tokens[i], 1000, now) != 0, "seed %s", names[i])
	}
	gather_db_close(&db)

	config: res.Server_Config
	sv := gtest_start_gather(t, &config, SSF3_TEST_PORT_5, db_path)
	defer free(sv)
	defer server_destroy(sv)

	clients: [4]^GTest_Client
	for i in 0 ..< 4 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], SSF3_TEST_PORT_5), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([dynamic]^GTest_Client)
	defer delete(live)
	for c in clients do append(&live, c)
	testing.expect(t, ssf3_clients_ready(sv, live[:]), "all four connected")
	p1, p2, p3, p4 := clients[0], clients[1], clients[2], clients[3]

	// P1 and P2 start the idle deathmatch; P3 and P4 start SSF3.
	gtest_action(p1, .Join_Deathmatch, 0)
	gtest_action(p2, .Join_Deathmatch, 0)
	for _ in 0 ..< 60 {
		gtest_pump(sv, live[:], 1)
		if !server_paused(sv) do break
	}
	testing.expect(t, !server_paused(sv), "the deathmatch plays with P1 and P2")
	gtest_ssf3_action(p3, .Join, .Ryu)
	gtest_pump(sv, live[:], 6)
	gtest_ssf3_action(p4, .Join, .Ken)
	testing.expect(t, ssf3_wait_phase(sv, live[:], .Countdown, 60), "P4 starts the SSF3 Countdown")
	testing.expect(t, ssf3_skip_to(sv, live[:], .Fighting), "SSF3 Fighting starts")
	testing.expect(t, sv.gather.ssf3.active && sv.gather.ssf3.phase == .Fighting, "SSF3 is fighting")
	_, dm_playing := sv.game.round.phase.(game.Playing)
	testing.expect(t, dm_playing, "the deathmatch plays while SSF3 fights")
	testing.expect(t, ssf3_test_dm_count(sv) == 2, "P1 and P2 are still in the deathmatch")
	dm_map := sv.map_name

	// The deathmatch map times out and rotates during the SSF3 round.
	sv.game.round.time_left = 2
	for _ in 0 ..< 10 {
		gtest_pump(sv, live[:], 1)
		if _, ended := sv.game.round.phase.(game.Ended); ended do break
	}
	_, dm_ended := sv.game.round.phase.(game.Ended)
	testing.expect(t, dm_ended, "the deathmatch map ends on time while SSF3 fights")
	testing.expect(t, sv.gather.ssf3.phase == .Fighting, "SSF3 keeps fighting while the deathmatch round ends")
	gtest_pump(sv, live[:], game.ROUND_END_TICKS + 35)
	testing.expect(t, sv.gather.ssf3.phase == .Fighting, "SSF3 keeps fighting through the deathmatch map change")
	testing.expect(t, utils.short_string_text(&sv.map_name) != utils.short_string_text(&dm_map), "the deathmatch moved to its next map")
	_, dm_next_playing := sv.game.round.phase.(game.Playing)
	testing.expect(t, dm_next_playing && sv.game.settings.mode == .Deathmatch, "the next deathmatch map plays alongside SSF3")
	rounds, _, rounds_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM deathmatch_rounds", nil)
	testing.expect(t, rounds_ok)
	testing.expect(t, rounds == i64(1), "the timed-out deathmatch round was saved while SSF3 ran")
	matches, _, matches_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM ssf3_matches", nil)
	testing.expect(t, matches_ok)
	testing.expect_value(t, matches, i64(0)) // the SSF3 match is still unfinished
}

// Online SSF3 now uses the chosen primary and secondary powers rather than a named
// character: the frame carries the loadout, the melee/throw ratios apply, and the
// legacy gostek archetype (and DB history) follows the primary power.
@(test)
ssf3_sim_custom_power_loadout :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	s := &sv.gather.ssf3
	s^ = {}
	s.active = true
	s.phase = .Waiting
	s.round = 1
	s.champion = net.SSF3_Player{slot = 0, fighter = .Ken, name = sv.players[0].name, primary_power = .Shoryuken, secondary_power = .Yoga_Flame}
	s.challenger = net.SSF3_Player{slot = 1, fighter = .Ryu, name = sv.players[1].name, primary_power = .Hadouken, secondary_power = .Rolling_Attack}
	ssf3_clear_result(s)
	ssf3_begin_match(sv)
	s.timer = 1
	ssf3_tick(sv)
	f := ssf3_frame_of(sv)
	testing.expect_value(t, f.fighters[0].primary_power, net.SSF3_Primary_Power.Shoryuken)
	testing.expect_value(t, f.fighters[0].secondary_power, net.SSF3_Secondary_Power.Yoga_Flame)
	testing.expect_value(t, f.fighters[1].primary_power, net.SSF3_Primary_Power.Hadouken)
	testing.expect_value(t, f.fighters[1].secondary_power, net.SSF3_Secondary_Power.Rolling_Attack)
	testing.expect_value(t, s.champion.fighter, net.SSF3_Fighter.Ken) // legacy archetype follows primary
	testing.expect_value(t, s.challenger.fighter, net.SSF3_Fighter.Ryu)

	// P1's secondary Yoga Flame (melee, 13 damage) hits P2 at 450.
	ssf3_test_ready_pair(s)
	ssf3_test_step(sv, 0, net.SSF3_INPUT_SECONDARY, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Secondary)
	for _ in 0 ..< 25 {
		if s.fighters[1].health < 100 do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect_value(t, s.fighters[1].health, i32(87))

	// P2's primary Hadouken (throw, 11 base -> 9) hits P1 from 600.
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 600.0
	ssf3_test_step(sv, 0, 0, net.SSF3_INPUT_DOWN, 0)
	ssf3_test_step(sv, 0, 0, net.SSF3_INPUT_LEFT, net.SSF3_INPUT_LIGHT)
	testing.expect_value(t, s.fighters[1].attack, net.SSF3_Attack.Special)
	for _ in 0 ..< 80 {
		if s.fighters[0].health < 100 do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect_value(t, s.fighters[0].health, i32(91))
}

// Choosing a loadout updates a queued player's powers and legacy archetype; a live
// fighter's selection is refused.
@(test)
ssf3_custom_power_selection :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer ssf3_test_release(sv)
	sv.players[2].joined = true
	utils.short_string_set(&sv.players[2].name, "P3")
	s := &sv.gather.ssf3
	ssf3_test_lobby(sv, 0, .Ryu)
	s.queue[0] = ssf3_player_of(sv, 2, .Hadouken, .Shoryuken)
	s.queue_count = 1
	ssf3_select_powers(sv, 2, .Yoga_Fire, .Rolling_Attack)
	testing.expect_value(t, s.queue[0].primary_power, net.SSF3_Primary_Power.Yoga_Fire)
	testing.expect_value(t, s.queue[0].secondary_power, net.SSF3_Secondary_Power.Rolling_Attack)
	testing.expect_value(t, s.queue[0].fighter, net.SSF3_Fighter.Dhalsim)
}
