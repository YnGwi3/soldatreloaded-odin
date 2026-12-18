package server

import "core:os"
import "core:testing"
import "core:time"

import "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"

// SSF3 tests: direct simulation of the fighting mechanics and real-socket tests of the
// lobby, queue, DM priority, forfeits, ratings and the state/frame wire.
//
//   odin test apps/server -define:ODIN_TEST_THREADS=1

SSF3_TEST_PORT_1 :: 40052
SSF3_TEST_PORT_2 :: 40053
SSF3_TEST_PORT_3 :: 40056
SSF3_TEST_PORT_4 :: 40057

// ── Direct simulation helpers (no sockets, no DB) ─────────────────────────────────

ssf3_test_server :: proc() -> ^Server {
	sv := new(Server)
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
	s.champion = net.SSF3_Player{slot = 0, fighter = f0, name = sv.players[0].name}
	s.challenger = net.SSF3_Player{slot = 1, fighter = f1, name = sv.players[1].name}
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
	s.champion = net.SSF3_Player{slot = u8(champion), fighter = fighter, name = sv.players[champion].name}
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
		f.roll_ticks = 0
		f.cannon_ticks = 0
		f.air_mode = .None
		f.jump_ticks = 0
		f.roll_facing_left = false
		f.prone_superman = false
		f.jetting = false
		f.jump_boost = false
		f.attack_dir = 0.0
		f.secondary_cd = 0
		f.inverse_ticks = 0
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

SSF3_Cannon_Landing :: struct {
	pre_x, pre_vx:   f32,
	post_x, post_vx: f32,
	inverse_ticks:   int,
	inverse_frame:   bool,
	landed:          bool,
}

// Jump, wait 10 short-hop ticks (optionally holding `jump_dir` for air control), press
// fresh JET (with W released, optionally with `dir_held`) to cannonball, then run until
// the landing tick and report the frame right before and after it.
ssf3_test_do_cannon :: proc(sv: ^Server, dir_held, jump_dir: u8) -> (res: SSF3_Cannon_Landing) {
	s := &sv.gather.ssf3
	ssf3_test_ready_pair(s)
	s.fighters[0].x = 600.0
	s.fighters[1].x = 1600.0
	ssf3_test_step(sv, net.SSF3_INPUT_UP | jump_dir, 0, 0, 0)
	for _ in 0 ..< 10 do ssf3_test_step(sv, jump_dir, 0, 0, 0)
	ssf3_test_step(sv, dir_held, 0, 0, 0, net.SSF3_INPUT_JET)
	if s.fighters[0].state != .Cannon do return res
	for _ in 0 ..< 80 {
		f := &s.fighters[0]
		pre_x, pre_vx := f.x, f.vx
		ssf3_test_step(sv, 0, 0, 0, 0)
		if f.state != .Cannon {
			frame := ssf3_frame_of(sv)
			res = {
				pre_x = pre_x, pre_vx = pre_vx,
				post_x = f.x, post_vx = f.vx,
				inverse_ticks = f.inverse_ticks,
				inverse_frame = frame.fighters[0].inverse,
				landed = true,
			}
			return
		}
	}
	return
}

// ── Simulation tests ──────────────────────────────────────────────────────────────

// Movement, jump, crouch, a light hit, block (20% chip, blockstun, pushback), and a
// light -> heavy chain counting as a two-hit combo that resets when the hitstun ends.
@(test)
ssf3_sim_movement_block_attack_combo :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer free(sv)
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

	// Jump: pressing up leaves the ground, gravity brings it back down.
	ssf3_test_step(sv, 0, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	testing.expect(t, s.fighters[0].y > 0.0 && !s.fighters[0].grounded, "jump leaves the ground")
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Jump)
	for _ in 0 ..< 80 {
		if s.fighters[0].grounded do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect(t, s.fighters[0].grounded && s.fighters[0].y == 0.0, "the jump lands")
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

// Each character's special triggers from its facing-relative direction sequence plus the
// right attack button: Hadouken, Shoryuken, Electric Thunder and Yoga Fire.
@(test)
ssf3_sim_specials :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer free(sv)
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
	testing.expect_value(t, s.fighters[1].health, i32(89)) // 100 - 11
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

	// Dhalsim: Back, Down + Heavy -> Yoga Fire projectile (12); he has the longest reach.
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
	testing.expect_value(t, s.fighters[1].health, i32(88)) // 100 - 12
	testing.expect(t, ssf3_reach(.Dhalsim) > ssf3_reach(.Ryu), "Dhalsim has longer normal reach")
}

// Rounds, match end and the tie-breaks: best of three, the 3/2/4-second pauses, the
// total-health tie-break after three rounds, and a drawn match returning the challenger
// to the queue with no result.
@(test)
ssf3_sim_rounds_tiebreak_draw :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer free(sv)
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
	defer free(sv)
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
	testing.expect_value(t, s.restart_dm_pending, true) // gather_tick restarts the idle deathmatch

	// Challenger disconnects during the Countdown: the champion wins by forfeit.
	s^ = {}
	s.active = true
	s.phase = .Waiting
	s.round = 1
	s.champion = net.SSF3_Player{slot = 0, fighter = .Ryu, name = sv.players[0].name}
	s.challenger = net.SSF3_Player{slot = 1, fighter = .Ken, name = sv.players[1].name}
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
	defer free(sv)
	for i in 2 ..< 11 {
		sv.players[i].joined = true
		utils.short_string_set(&sv.players[i].name, "Q")
	}
	ssf3_test_match(sv, .Ryu, .Ken)
	s := &sv.gather.ssf3
	testing.expect_value(t, s.phase, net.SSF3_Phase.Fighting)
	for i in 2 ..< 10 {
		ssf3_join(sv, game.Soldier_Id(i), .Ryu)
	}
	testing.expect_value(t, s.queue_count, SSF3_QUEUE_MAX)
	testing.expect_value(t, s.queue[0].slot, u8(2))
	testing.expect_value(t, s.queue[7].slot, u8(9))
	ssf3_join(sv, game.Soldier_Id(10), .Ken) // the ninth challenger
	testing.expect_value(t, s.queue_count, SSF3_QUEUE_MAX)
	testing.expect_value(t, s.queue[7].slot, u8(9))
	testing.expect(t, !ssf3_is_participant(s, 10), "the ninth challenger is not in SSF3")
}

// Soldat movement without a jet: run momentum, friction, air control/drift, jump momentum,
// hold-W variable jump height, and the 0..2000 stage bounds.
@(test)
ssf3_sim_momentum_jump_bounds :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer free(sv)
	s := &sv.gather.ssf3
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0

	// Run: acceleration (not an instant step), max run speed, then steady speed.
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	testing.expect(t, abs(s.fighters[0].vx - SSF3_GROUND_ACCEL) < 0.001, "the first run tick only starts accelerating")
	testing.expect(t, s.fighters[0].x > 400.0 && s.fighters[0].state == .Walk, "moving with momentum shows Walk")
	for _ in 0 ..< 4 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	testing.expect(t, abs(s.fighters[0].vx - ssf3_speed(.Ryu)) < 0.001, "run speed reaches the character maximum")
	x_at_run := s.fighters[0].x
	for _ in 0 ..< 3 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	testing.expect(t, abs(s.fighters[0].x - (x_at_run + 3 * ssf3_speed(.Ryu))) < 0.001, "run speed holds steady")
	// Release: friction decays momentum over several ticks.
	ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect(t, abs(s.fighters[0].vx - (ssf3_speed(.Ryu) - SSF3_GROUND_FRICTION)) < 0.001, "friction starts when input is released")
	x_after_release := s.fighters[0].x
	ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect(t, s.fighters[0].x > x_after_release, "momentum still slides after releasing the key")
	for _ in 0 ..< 30 {
		if s.fighters[0].vx == 0.0 do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect_value(t, s.fighters[0].vx, f32(0.0))
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Idle)

	// A jump preserves horizontal momentum.
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	for _ in 0 ..< 5 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Jump)
	testing.expect(t, abs(s.fighters[0].vx - ssf3_speed(.Ryu)) < 0.001, "the jump preserves run momentum")
	x_jump_start := s.fighters[0].x
	for _ in 0 ..< 5 do ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect(t, s.fighters[0].x > x_jump_start + 15.0, "horizontal momentum carries through the air")
	testing.expect(t, abs(s.fighters[0].vx - ssf3_speed(.Ryu)) < 0.001, "air momentum is preserved without input")

	// Air control builds horizontal speed in the held direction while airborne.
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	x_air_start := s.fighters[0].x
	for _ in 0 ..< 8 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	testing.expect(t, s.fighters[0].vx > 2.0, "air control accelerates toward the held direction")
	testing.expect(t, s.fighters[0].x > x_air_start + 5.0, "air drift moves the fighter")

	// Hold W = full jump; release W early = short hop.
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	full_peak := s.fighters[0].y
	for _ in 0 ..< 100 {
		if s.fighters[0].grounded do break
		ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
		if s.fighters[0].y > full_peak do full_peak = s.fighters[0].y
	}
	testing.expect(t, s.fighters[0].grounded, "the full jump lands")
	testing.expect(t, full_peak > 100.0, "holding W gives a full-height jump")
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	short_peak := s.fighters[0].y
	for _ in 0 ..< 100 {
		if s.fighters[0].grounded do break
		ssf3_test_step(sv, 0, 0, 0, 0)
		if s.fighters[0].y > short_peak do short_peak = s.fighters[0].y
	}
	testing.expect(t, s.fighters[0].grounded, "the short hop lands")
	testing.expect(t, short_peak < full_peak * 0.6, "releasing W early gives a short hop")

	// Stage bounds: x is clamped to 0..2000 and the wall stops momentum.
	ssf3_test_ready_pair(s)
	s.fighters[0].x = 10.0
	s.fighters[1].x = 1500.0
	for _ in 0 ..< 40 do ssf3_test_step(sv, net.SSF3_INPUT_LEFT, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].x, SSF3_STAGE_MIN)
	testing.expect_value(t, s.fighters[0].vx, f32(0.0))
	ssf3_test_ready_pair(s)
	s.fighters[0].x = 1990.0
	s.fighters[1].x = 1500.0
	for _ in 0 ..< 40 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].x, SSF3_STAGE_MAX)
	testing.expect_value(t, s.fighters[0].vx, f32(0.0))
	testing.expect_value(t, SSF3_STAGE_MAX, f32(2000.0))
	testing.expect_value(t, SSF3_START_X_0, f32(500.0))
	testing.expect_value(t, SSF3_START_X_1, f32(1500.0))
}

// Soldat roll: S while moving on the ground, 18 ticks at 1.6x run speed, no attack/block/
// secondary during it, jump-out keeps the momentum, hit cancels it; S while standing still
// stays a crouch.
@(test)
ssf3_sim_roll :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer free(sv)
	s := &sv.gather.ssf3
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0

	// Standing still with S: crouch, never a roll.
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Crouch)
	testing.expect_value(t, s.fighters[0].roll_ticks, 0)
	testing.expect_value(t, s.fighters[0].x, f32(400.0))
	for _ in 0 ..< 4 do ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Crouch)
	testing.expect_value(t, s.fighters[0].roll_ticks, 0)
	testing.expect_value(t, s.fighters[0].x, f32(400.0))
	ssf3_test_step(sv, 0, 0, 0, 0)

	// Running and pressing S starts an 18-tick roll at 1.6x run speed.
	for _ in 0 ..< 3 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	testing.expect(t, s.fighters[0].vx > 2.0, "running before the roll")
	x_before_roll := s.fighters[0].x
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Roll)
	testing.expect_value(t, s.fighters[0].roll_ticks, SSF3_ROLL_TICKS)
	testing.expect(t, abs(s.fighters[0].vx - ssf3_speed(.Ryu) * SSF3_ROLL_SPEED_MULT) < 0.001, "the roll burst is 1.6x run speed")
	testing.expect(t, s.fighters[0].crouching && !s.fighters[0].blocking && s.fighters[0].attack == .None, "the roll is crouched, not blocking or attacking")
	testing.expect_value(t, s.fighters[0].x, x_before_roll) // movement starts on the next tick
	rf := ssf3_frame_of(sv)
	testing.expect_value(t, rf.fighters[0].state, net.SSF3_Fighter_State.Roll)
	testing.expect_value(t, rf.fighters[0].timer, u16(SSF3_ROLL_TICKS))
	testing.expect_value(t, rf.fighters[0].attack, net.SSF3_Attack.None)
	for k in 0 ..< 17 {
		ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0)
		testing.expectf(t, s.fighters[0].state == .Roll, "still rolling at tick %d", k)
	}
	testing.expect_value(t, s.fighters[0].roll_ticks, 1)
	testing.expect_value(t, ssf3_frame_of(sv).fighters[0].timer, u16(1))
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0) // the 18th roll tick ends it
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Idle)
	testing.expect_value(t, s.fighters[0].roll_ticks, 0)
	testing.expect(t, abs(s.fighters[0].x - (x_before_roll + f32(SSF3_ROLL_TICKS) * ssf3_speed(.Ryu) * SSF3_ROLL_SPEED_MULT)) < 0.01, "the roll covers 18 bursts")
	testing.expect(t, abs(s.fighters[0].vx - ssf3_speed(.Ryu)) < 0.001, "the roll ends at run speed")

	// A fresh S while still sliding with no direction held rolls in the momentum direction.
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	ssf3_test_step(sv, 0, 0, 0, 0) // friction: still sliding above the roll threshold
	testing.expect(t, s.fighters[0].vx > SSF3_ROLL_MIN_SPEED, "still sliding before the roll")
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Roll)
	testing.expect(t, abs(s.fighters[0].vx - ssf3_speed(.Ryu) * SSF3_ROLL_SPEED_MULT) < 0.001, "the roll follows the residual momentum")

	// During a roll, attack/block/secondary inputs are ignored; UP jumps out keeping the
	// roll momentum.
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	for _ in 0 ..< 3 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	x_roll2_start := s.fighters[0].x
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Roll)
	for _ in 0 ..< 3 {
		ssf3_test_step(sv, net.SSF3_INPUT_DOWN, net.SSF3_INPUT_LIGHT | net.SSF3_INPUT_BLOCK | net.SSF3_INPUT_SECONDARY, 0, 0)
	}
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Roll)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.None)
	testing.expect_value(t, s.fighters[0].blocking, false)
	testing.expect_value(t, s.fighters[0].secondary_cd, 0)
	testing.expect(t, s.fighters[0].x > x_roll2_start + 10.0, "the roll still moved")
	roll_vx := s.fighters[0].vx
	ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Jump)
	testing.expect_value(t, s.fighters[0].roll_ticks, 0)
	testing.expect(t, !s.fighters[0].grounded && s.fighters[0].y > 0.0, "UP jumps out of the roll")
	testing.expect(t, abs(s.fighters[0].vx - roll_vx) < 0.001, "the jump out keeps the roll momentum")
	for _ in 0 ..< 60 {
		if s.fighters[0].grounded do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect(t, s.fighters[0].grounded, "the jump out lands")

	// A roll is not invulnerable: the opponent's light hits and cancels it.
	ssf3_test_ready_pair(s)
	s.fighters[0].x = 450.0
	s.fighters[1].x = 500.0
	for _ in 0 ..< 3 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, net.SSF3_INPUT_LIGHT) // P1 rolls, P2 (Ken) lights
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Roll)
	for _ in 0 ..< 12 {
		if s.fighters[0].health < 100 do break
		ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0)
	}
	testing.expect_value(t, s.fighters[0].health, i32(96)) // Ken's light is 4
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Hit)
	testing.expect_value(t, s.fighters[0].roll_ticks, 0)
}

// Cannonball and inverse cannonball: fresh JET in the air with W released, regular vs
// inverse landing bonuses and the inverse flash, no direction = facing direction, chainable
// landing momentum, and the max-time timeout.
@(test)
ssf3_sim_cannonball :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer free(sv)
	s := &sv.gather.ssf3

	// Inverse: moving toward the opponent (Right held) when the fresh jet starts the flip.
	ssf3_test_match(sv, .Ryu, .Ken)
	land := ssf3_test_do_cannon(sv, net.SSF3_INPUT_RIGHT, net.SSF3_INPUT_RIGHT)
	testing.expect(t, land.landed, "a fresh jet in the air starts a cannonball and lands")
	testing.expect(t, abs(land.pre_vx - ssf3_speed(.Ryu) * SSF3_CANNON_SPEED_MULT) < 0.001, "the cannonball bursts at 2.2x run speed")
	testing.expect(t, abs(land.post_vx - land.pre_vx * SSF3_INVERSE_BONUS) < 0.001, "the inverse landing multiplies vx by 1.07")
	testing.expect(t, abs(land.post_x - (land.pre_x + land.pre_vx + SSF3_INVERSE_STEP)) < 0.01, "the inverse landing adds a 5-unit forward step")
	testing.expect_value(t, land.inverse_ticks, SSF3_INVERSE_FLASH_TICKS)
	testing.expect(t, land.inverse_frame, "the landing frame has inverse=true")
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Idle)
	testing.expect(t, s.fighters[0].x < 1600.0, "still on the near side of the opponent")

	// Momentum persists on landing: an immediate jump keeps it, and another cannonball
	// chains across the stage.
	land_x, land_vx := land.post_x, land.post_vx
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_UP, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Jump)
	testing.expect(t, abs(s.fighters[0].vx - land_vx) < 0.001, "the jump keeps the inverse landing momentum")
	for _ in 0 ..< 2 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	testing.expect(t, abs(s.fighters[0].vx - land_vx) < 0.001, "air control does not reduce faster momentum")
	testing.expect(t, s.fighters[0].x > land_x + land_vx, "the carried momentum moves the jumper")
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Cannon)
	testing.expect(t, abs(s.fighters[0].vx - ssf3_speed(.Ryu) * SSF3_CANNON_SPEED_MULT) < 0.001, "the second cannonball bursts again at 2.2x run speed")
	for _ in 0 ..< 80 {
		if s.fighters[0].state != .Cannon do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect(t, s.fighters[0].state != .Cannon, "the second cannonball lands")
	testing.expect_value(t, s.fighters[0].inverse_ticks, SSF3_INVERSE_FLASH_TICKS)
	testing.expect(t, s.fighters[0].x > land_x + 100.0, "the chain covers much more ground")

	// The inverse flag flashes for 18 ticks after the landing.
	ssf3_test_match(sv, .Ryu, .Ken)
	land = ssf3_test_do_cannon(sv, net.SSF3_INPUT_RIGHT, net.SSF3_INPUT_RIGHT)
	testing.expect(t, land.landed && land.inverse_ticks == SSF3_INVERSE_FLASH_TICKS, "landed inverse")
	for k in 0 ..< 17 {
		ssf3_test_step(sv, 0, 0, 0, 0)
		testing.expectf(t, ssf3_frame_of(sv).fighters[0].inverse, "inverse should still flash at tick %d", k)
	}
	testing.expect_value(t, s.fighters[0].inverse_ticks, 1)
	ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].inverse_ticks, 0)
	testing.expect_value(t, ssf3_frame_of(sv).fighters[0].inverse, false)

	// Regular: moving away from the opponent (Left held) gets no bonus and inverse=false.
	ssf3_test_match(sv, .Ryu, .Ken)
	land = ssf3_test_do_cannon(sv, net.SSF3_INPUT_LEFT, net.SSF3_INPUT_LEFT)
	testing.expect(t, land.landed, "the regular cannonball lands")
	testing.expect(t, abs(land.pre_vx + ssf3_speed(.Ryu) * SSF3_CANNON_SPEED_MULT) < 0.001, "the regular cannonball heads away")
	testing.expect(t, abs(land.post_vx - land.pre_vx) < 0.001, "the regular landing adds no momentum")
	testing.expect(t, abs(land.post_x - (land.pre_x + land.pre_vx)) < 0.01, "the regular landing adds no step")
	testing.expect_value(t, land.inverse_ticks, 0)
	testing.expect(t, !land.inverse_frame, "a regular cannonball landing has inverse=false")
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Idle)

	// No direction held: the cannonball goes in the facing direction (toward the opponent
	// here), so it is an inverse.
	ssf3_test_match(sv, .Ryu, .Ken)
	land = ssf3_test_do_cannon(sv, 0, 0)
	testing.expect(t, land.landed, "the facing-direction cannonball lands")
	testing.expect(t, abs(land.pre_vx - ssf3_speed(.Ryu) * SSF3_CANNON_SPEED_MULT) < 0.001, "no direction uses the facing direction")
	testing.expect(t, land.inverse_frame && land.inverse_ticks == SSF3_INVERSE_FLASH_TICKS, "facing-direction landing is inverse")

	// No attacks, blocking or secondary while in Cannon.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[0].x = 600.0
	s.fighters[1].x = 1600.0
	ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	for _ in 0 ..< 10 do ssf3_test_step(sv, 0, 0, 0, 0)
	ssf3_test_step(sv, 0, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Cannon)
	ssf3_test_step(sv, 0, net.SSF3_INPUT_LIGHT | net.SSF3_INPUT_BLOCK | net.SSF3_INPUT_SECONDARY, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Cannon)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.None)
	testing.expect_value(t, s.fighters[0].blocking, false)
	testing.expect_value(t, s.fighters[0].secondary_cd, 0)

	// A fresh jet while W is held is a semi-cannonball: higher arc (its pop lifts vy to
	// SEMI_POP) and a smaller horizontal burst than the normal cannonball.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[0].x = 600.0
	s.fighters[1].x = 1600.0
	ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	for _ in 0 ..< 12 do ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Cannon)
	testing.expect_value(t, s.fighters[0].air_mode, SSF3_Air_Mode.Semi)
	testing.expect_value(t, s.fighters[0].vy, f32(SSF3_SEMI_POP))
	testing.expect(t, abs(s.fighters[0].vx - ssf3_speed(.Ryu) * SSF3_SEMI_SPEED_MULT) < 0.001, "the semi-cannonball bursts at 1.5x run speed")

	// The 50-tick max: the flip ends into a normal fall; that landing is not inverse.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[0].x = 600.0
	s.fighters[1].x = 1600.0
	ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	for _ in 0 ..< 10 do ssf3_test_step(sv, 0, 0, 0, 0)
	ssf3_test_step(sv, 0, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Cannon)
	s.fighters[0].cannon_ticks = 1
	ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Jump)
	testing.expect(t, !s.fighters[0].grounded, "still falling after the cannonball times out")
	for _ in 0 ..< 80 {
		if s.fighters[0].grounded do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect(t, s.fighters[0].grounded, "the timed-out fall lands")
	testing.expect_value(t, s.fighters[0].inverse_ticks, 0)
	testing.expect_value(t, ssf3_frame_of(sv).fighters[0].inverse, false)
}

// Regression: Ryu's Down,Forward+Light and Blanka's Down,Down+Light must still come out
// while running, where the fresh S starts a roll: a fresh light/heavy press matching the
// primary special cancels the roll into the primary Special (normal attacks/secondary
// remain ignored during a roll).
@(test)
ssf3_sim_special_cancels_roll :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer free(sv)
	s := &sv.gather.ssf3

	// Ryu: run right, S (roll starts from residual momentum), then Forward + Light.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 600.0
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	testing.expect(t, s.fighters[0].vx > 1.0, "Ryu is running")
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0) // fresh S while moving -> roll
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Roll)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, net.SSF3_INPUT_LIGHT, 0, 0) // Forward + J cancels the roll
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Attack)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Special)
	testing.expect_value(t, s.fighters[0].roll_ticks, 0)
	for _ in 0 ..< 80 {
		if s.fighters[1].health < 100 do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect_value(t, s.fighters[1].health, i32(89)) // Hadouken 11

	// Blanka: run right, S (roll), release and fresh S, then J.
	ssf3_test_match(sv, .Blanka, .Ryu)
	ssf3_test_ready_pair(s) // P2 at 450: close enough for Electric Thunder after the roll
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0) // first S -> roll
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Roll)
	ssf3_test_step(sv, 0, 0, 0, 0) // release S: still rolling
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Roll)
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0) // second fresh S: still rolling
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Roll)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, net.SSF3_INPUT_LIGHT, 0, 0) // J cancels the roll
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Attack)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Special)
	testing.expect_value(t, s.fighters[0].roll_ticks, 0)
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
	defer free(sv)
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
	// facing left. (Movement ignores the aim bits.)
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
	defer free(sv)
	sv.players[2].joined = true
	utils.short_string_set(&sv.players[2].name, "P3")
	s := &sv.gather.ssf3

	// A non-champion cannot start practice from the waiting room.
	ssf3_test_lobby(sv, 0, .Ryu)
	ssf3_practice_action(sv, 1, .Ken)
	testing.expect(t, !s.practice && s.phase == .Waiting && s.active, "a non-champion can't start practice")
	testing.expect_value(t, s.champion.slot, u8(0))
	testing.expect_value(t, s.challenger.slot, u8(SSF3_NO_SLOT))
	testing.expect_value(t, s.challenger.name.length, u8(0))

	// The waiting champion starts practice: dummy challenger, countdown, no rounds/result.
	ssf3_practice_action(sv, 0, .Ryu)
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
	ssf3_practice_action(sv, 1, .Ken)
	testing.expect(t, s.practice && s.phase == .Countdown && s.champion.slot == 0, "a non-champion can't stop practice")

	// Champion may switch fighter during the practice countdown; the live fighter follows.
	ssf3_select_fighter(sv, 0, .Ken)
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
	ssf3_select_fighter(sv, 0, .Blanka)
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
	ssf3_practice_action(sv, 0, .Ryu)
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
	ssf3_practice_action(sv, 0, .Ryu)
	testing.expect(t, s.practice && s.phase == .Countdown, "practice started again")
	testing.expect_value(t, s.champion.fighter, net.SSF3_Fighter.Blanka) // action fighter ignored for the waiting champion
	ssf3_join(sv, 1, .Ken)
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
	ssf3_practice_action(sv, 0, .Ryu)
	ssf3_practice_action(sv, 1, .Ryu)
	testing.expect(t, !s.practice && s.phase == .Fighting && s.champion.slot == 0 && s.challenger.slot == 1, "practice is unavailable during a rated match")

	// Champion .Leave during practice leaves SSF3 normally: no dummy forfeit, no result,
	// no rating state; the lobby goes inactive and the idle deathmatch can restart.
	ssf3_test_lobby(sv, 0, .Ryu)
	ssf3_practice_action(sv, 0, .Ryu)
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
	testing.expect_value(t, s.restart_dm_pending, true)

	// Champion disconnecting during practice promotes the queued challenger instead:
	// still no forfeit, dummy win or practice left behind.
	ssf3_test_lobby(sv, 0, .Ryu)
	s.queue[0] = net.SSF3_Player{slot = 1, fighter = .Ken, name = sv.players[1].name}
	s.queue_count = 1
	ssf3_practice_action(sv, 0, .Ryu)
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
	testing.expect_value(t, s.restart_dm_pending, false)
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
	ssf3_practice_action(sv, 1, .Ken)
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
	defer free(sv)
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
	testing.expect_value(t, f.fighters[0].inverse, false)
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
	testing.expect_value(t, s.fighters[1].health, i32(88)) // 100 - 12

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

// The secondary power cannot start during an attack, roll, cannonball, hitstun, block or
// blockstun (and pressing U then does not spend the cooldown).
@(test)
ssf3_sim_secondary_locked_states :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer free(sv)
	s := &sv.gather.ssf3

	// During an attack.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	ssf3_test_step(sv, 0, net.SSF3_INPUT_LIGHT, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Light)
	ssf3_test_step(sv, 0, net.SSF3_INPUT_LIGHT | net.SSF3_INPUT_SECONDARY, 0, 0)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Light)
	testing.expect_value(t, s.fighters[0].secondary_cd, 0)

	// During a roll.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	for _ in 0 ..< 3 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0)
	ssf3_test_step(sv, 0, net.SSF3_INPUT_SECONDARY, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Roll)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.None)
	testing.expect_value(t, s.fighters[0].secondary_cd, 0)

	// During a cannonball.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[0].x = 600.0
	s.fighters[1].x = 1600.0
	ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	for _ in 0 ..< 10 do ssf3_test_step(sv, 0, 0, 0, 0)
	ssf3_test_step(sv, 0, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Cannon)
	ssf3_test_step(sv, 0, net.SSF3_INPUT_SECONDARY, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Cannon)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.None)
	testing.expect_value(t, s.fighters[0].secondary_cd, 0)

	// Holding block.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	ssf3_test_step(sv, 0, net.SSF3_INPUT_BLOCK | net.SSF3_INPUT_SECONDARY, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Block)
	testing.expect_value(t, s.fighters[0].secondary_cd, 0)

	// During a jump (not grounded).
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_ready_pair(s)
	s.fighters[1].x = 1500.0
	ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	ssf3_test_step(sv, 0, net.SSF3_INPUT_SECONDARY, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Jump)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.None)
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

// Join/queue/champion/winner-stays/next challenger with the full wire: DM priority and
// cancelled deathmatch statistics, Join_Deathmatch refused, state and frame messages to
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

	// Two players in the idle deathmatch; the first SSF3 join cancels the waiting room
	// without writing deathmatch statistics and clears all DM/pause state.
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
	testing.expect(t, !sv.players[p1.slot].dm_joined && !sv.players[p2.slot].dm_joined, "deathmatch participants were cleared")
	testing.expect_value(t, sv.gather.dm_player_count, 0)
	testing.expect_value(t, sv.gather.dm_recorded, true)
	testing.expect(t, sv.pause_owner == nil && !sv.pause_dm, "pause flags were cleared")
	_, dm_ended := sv.game.round.phase.(game.Ended)
	testing.expect(t, dm_ended, "the idle deathmatch round was stopped")
	dm_rounds, _, dm_rounds_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM deathmatch_rounds", nil)
	testing.expect(t, dm_rounds_ok)
	testing.expect_value(t, dm_rounds, i64(0)) // no deathmatch stats written for the cancelled round
	// The state reached every client, including the spectators.
	gtest_pump(sv, live[:], 6)
	for c in live {
		testing.expectf(t, c.ssf3_state.active && c.ssf3_state.phase == .Waiting && c.ssf3_state.champion.slot == u8(p1.slot), "%s saw SSF3 waiting with P1", c.name)
		testing.expect_value(t, c.ssf3_state.champion.fighter, net.SSF3_Fighter.Ryu)
	}
	// Deathmatch joins are refused while SSF3 runs, and the DM round does not restart.
	gtest_action(p3, .Join_Deathmatch, 0)
	gtest_pump(sv, live[:], 10)
	testing.expect(t, !sv.players[p3.slot].dm_joined, "deathmatch join is refused while SSF3 runs")
	testing.expect(t, gtest_chat_text_has(p3, "SSF3 is running"), "and the refusal says why")
	_, still_ended := sv.game.round.phase.(game.Ended)
	testing.expect(t, still_ended && sv.gather.ssf3.active, "the deathmatch stays stopped while SSF3 runs")

	// P2 joins as the challenger: a 3-second Countdown and the first match begin.
	gtest_ssf3_action(p2, .Join, .Ken)
	testing.expect(t, ssf3_wait_phase(sv, live[:], .Countdown, 60), "the second join starts the Countdown")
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
		testing.expect_value(t, c.ssf3_frame.fighters[0].inverse, false)
	}
	// Wire-23 frame fields (still in wire 24) round-trip with non-zero values (Countdown frames read the sim
	// state directly; cooldown/flash do not count down until Fighting).
	sv.gather.ssf3.fighters[0].secondary_cd = 42
	sv.gather.ssf3.fighters[0].inverse_ticks = 5
	gtest_pump(sv, live[:], 3)
	for c in live {
		testing.expect_value(t, c.ssf3_frame.fighters[0].secondary_cd, u16(42))
		testing.expect_value(t, c.ssf3_frame.fighters[0].inverse, true)
		testing.expect_value(t, c.ssf3_frame.fighters[1].secondary_cd, u16(0))
		testing.expect_value(t, c.ssf3_frame.fighters[1].inverse, false)
	}
	sv.gather.ssf3.fighters[0].secondary_cd = 0
	sv.gather.ssf3.fighters[0].inverse_ticks = 0
	gtest_pump(sv, live[:], 3)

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

	// Fighter selection: a queue member may change; a fighter in the match may not; a
	// spectator can't pick yet.
	gtest_ssf3_action(p3, .Select_Fighter, .Dhalsim)
	gtest_pump(sv, live[:], 6)
	testing.expect_value(t, sv.gather.ssf3.queue[0].fighter, net.SSF3_Fighter.Dhalsim)
	gtest_ssf3_action(p2, .Select_Fighter, .Ryu)
	gtest_ssf3_action(p1, .Select_Fighter, .Blanka)
	gtest_pump(sv, live[:], 6)
	testing.expect_value(t, sv.gather.ssf3.challenger.fighter, net.SSF3_Fighter.Ken)
	testing.expect_value(t, sv.gather.ssf3.champion.fighter, net.SSF3_Fighter.Ryu)
	testing.expect(t, gtest_chat_text_has(p2, "can't change fighter during a match"), "the challenger can't switch mid-match")
	testing.expect(t, gtest_chat_text_has(p1, "can't change fighter during a match"), "the champion can't switch mid-match")
	gtest_ssf3_action(p5, .Select_Fighter, .Ken)
	gtest_pump(sv, live[:], 6)
	testing.expect(t, gtest_chat_text_has(p5, "Choose a fighter when you join SSF3."), "a spectator can't pick a fighter")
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

// Forfeits count for rating, champion promotion, the idle deathmatch restarting when SSF3
// empties, and a gather starting cancelling an unfinished SSF3 with no rating.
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

	// P3 (the last participant) leaves: SSF3 goes inactive and the idle deathmatch comes back.
	gtest_ssf3_action(p3, .Leave)
	for _ in 0 ..< 30 {
		gtest_pump(sv, live[:], 1)
		if !sv.gather.ssf3.active && !sv.gather.ssf3.restart_dm_pending do break
	}
	testing.expect(t, !sv.gather.ssf3.active, "SSF3 is inactive with nobody left")
	testing.expect_value(t, sv.gather.ssf3.phase, net.SSF3_Phase.Inactive)
	testing.expect_value(t, sv.gather.ssf3.restart_dm_pending, false)
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Idle)
	testing.expect(t, server_paused(sv), "the idle deathmatch waiting room restarts paused with nobody in")
	_, dm_paused := sv.game.round.phase.(game.Paused)
	testing.expect(t, dm_paused, "the restarted idle round is the paused deathmatch")
	gtest_pump(sv, live[:], 8)
	testing.expect(t, p4.ssf3_state.phase == .Inactive && !p4.ssf3_state.active, "clients saw SSF3 inactive")
	// Deathmatch joins work again.
	gtest_action(p4, .Join_Deathmatch, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect(t, sv.players[p4.slot].dm_joined, "deathmatch joins work after SSF3 ends")
	// Joining SSF3 again cancels the deathmatch and drops the joiner's DM state.
	gtest_ssf3_action(p4, .Join, .Ryu)
	for _ in 0 ..< 40 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.ssf3.active do break
	}
	testing.expect(t, sv.gather.ssf3.active, "SSF3 activates again")
	testing.expect(t, !sv.players[p4.slot].dm_joined, "the SSF3 joiner's own deathmatch state is dropped")
	testing.expect_value(t, sv.gather.dm_player_count, 0)
	testing.expect(t, sv.pause_owner == nil && !sv.pause_dm, "pause flags cleared again")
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
	testing.expect_value(t, sv.gather.ssf3.restart_dm_pending, false)
	match_rows_after, _, mra_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM ssf3_matches", nil)
	testing.expect(t, mra_ok)
	testing.expect_value(t, match_rows_after, match_rows_before) // no rating for the cancelled match
	gtest_pump(sv, live[:], 10)
	testing.expect(t, p5.ssf3_state.phase == .Inactive && !p5.ssf3_state.active, "clients saw SSF3 cancelled by the gather")
}

// Solo practice over real sockets and the database: `.Practice` from inactive cancels
// the idle deathmatch (same path as `.Join`), the state/frame wire carries the practice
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

	// Both in the idle deathmatch first, so practice's activation has to cancel it.
	gtest_action(p1, .Join_Deathmatch, 0)
	gtest_action(p2, .Join_Deathmatch, 0)
	for _ in 0 ..< 60 {
		gtest_pump(sv, live[:], 1)
		if !server_paused(sv) do break
	}
	testing.expect(t, !server_paused(sv), "the idle deathmatch plays")
	testing.expect(t, sv.players[p1.slot].dm_joined && sv.players[p2.slot].dm_joined, "both are in the deathmatch")

	// P1's .Practice from inactive joins as champion and starts practice; the DM is
	// cancelled without stats, exactly like a .Join activation.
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
	testing.expect(t, !sv.players[p1.slot].dm_joined && !sv.players[p2.slot].dm_joined, "practice activation cleared the deathmatch")
	testing.expect_value(t, sv.gather.dm_player_count, 0)
	testing.expect_value(t, sv.gather.dm_recorded, true)
	_, dm_ended := sv.game.round.phase.(game.Ended)
	testing.expect(t, dm_ended, "the idle deathmatch round was stopped")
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

// Soldat flat-ground movement 1: full/half/aborted jumps, side and back jumps, no
// auto-rejump, forward/back rolls, jet roll, hard roll, glide roll, inverse roll and
// jumping out of a roll.
@(test)
ssf3_sim_jet_jumps_rolls :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer free(sv)
	s := &sv.gather.ssf3

	// Full jump: holding W gives the high arc.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	full_y := f32(0.0)
	for _ in 0 ..< 20 {
		ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
		full_y = max(full_y, s.fighters[0].y)
	}
	for _ in 0 ..< 120 {
		if s.fighters[0].grounded do break
		ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
		full_y = max(full_y, s.fighters[0].y)
	}
	testing.expect(t, full_y > 100.0, "full jump is high")
	testing.expect(t, s.fighters[0].grounded && s.fighters[0].state == .Idle, "full jump lands")

	// Half jump: releasing W after a few air ticks cuts the rise.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	for _ in 0 ..< 5 do ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	half_y := s.fighters[0].y
	for _ in 0 ..< 100 {
		if s.fighters[0].grounded do break
		ssf3_test_step(sv, 0, 0, 0, 0)
		half_y = max(half_y, s.fighters[0].y)
	}
	testing.expect(t, half_y > 30.0 && half_y < full_y - 10.0, "early W release gives a half jump")

	// Aborted jump: releasing W at once is a short hop.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	aborted_y := f32(0.0)
	for _ in 0 ..< 100 {
		if s.fighters[0].grounded do break
		ssf3_test_step(sv, 0, 0, 0, 0)
		aborted_y = max(aborted_y, s.fighters[0].y)
	}
	testing.expect(t, aborted_y > 10.0 && aborted_y < half_y, "an immediate release is an aborted hop")

	// No auto-rejump: holding W through the landing stays on the ground; a fresh press jumps.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	for _ in 0 ..< 120 {
		ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
		if s.fighters[0].grounded do break
	}
	testing.expect(t, s.fighters[0].grounded && s.fighters[0].state == .Idle, "holding W lands without auto-rejump")
	for _ in 0 ..< 4 do ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	testing.expect(t, s.fighters[0].grounded && s.fighters[0].state == .Idle, "W held on the ground does not re-jump")
	ssf3_test_step(sv, 0, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	testing.expect(t, !s.fighters[0].grounded && s.fighters[0].state == .Jump, "a fresh W press jumps")

	// Side jump: direction toward facing at takeoff boosts horizontally; holding W goes
	// higher and further than tapping it.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_UP, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Jump)
	testing.expect_value(t, s.fighters[0].vx, SSF3_SIDE_JUMP_SPEED)
	full_side_x, full_side_y := s.fighters[0].x, s.fighters[0].y
	for _ in 0 ..< 120 {
		ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_UP, 0, 0, 0)
		full_side_x = s.fighters[0].x
		full_side_y = max(full_side_y, s.fighters[0].y)
		if s.fighters[0].grounded do break
	}
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_UP, 0, 0, 0)
	tap_side_x, tap_side_y := s.fighters[0].x, s.fighters[0].y
	for _ in 0 ..< 120 {
		ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0) // W released: the side jump is tapped
		tap_side_x = s.fighters[0].x
		tap_side_y = max(tap_side_y, s.fighters[0].y)
		if s.fighters[0].grounded do break
	}
	testing.expect(t, full_side_x > tap_side_x + 10.0, "holding W in a side jump goes further")
	testing.expect(t, full_side_y > tap_side_y + 10.0, "holding W in a side jump goes higher")
	testing.expect(t, full_side_x > SSF3_START_X_0 + 30.0, "the side jump travels forward")

	// Backjump: holding the opposite direction while running forward at takeoff cancels
	// the forward momentum and jumps back.
	ssf3_test_match(sv, .Ryu, .Ken)
	for _ in 0 ..< 5 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	run_x := s.fighters[0].x
	testing.expect(t, s.fighters[0].vx > 3.5, "running right before the backjump")
	ssf3_test_step(sv, net.SSF3_INPUT_LEFT | net.SSF3_INPUT_UP, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Jump)
	testing.expect_value(t, s.fighters[0].vx, -SSF3_BACKJUMP_SPEED)
	for _ in 0 ..< 5 do ssf3_test_step(sv, net.SSF3_INPUT_LEFT | net.SSF3_INPUT_UP, 0, 0, 0)
	testing.expect(t, s.fighters[0].x < run_x, "the backjump moves back against the old momentum")

	// Forward roll (S+direction toward facing).
	ssf3_test_match(sv, .Ryu, .Ken)
	for _ in 0 ..< 3 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_DOWN, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Roll)
	testing.expect(t, abs(s.fighters[0].vx - ssf3_speed(.Ryu) * SSF3_ROLL_SPEED_MULT) < 0.001, "roll bursts at 1.6x run speed")
	roll_x := s.fighters[0].x
	for _ in 0 ..< 3 do ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect(t, s.fighters[0].state == .Roll && s.fighters[0].x > roll_x + 10.0, "the forward roll travels right")

	// Back roll (S+direction away from facing).
	ssf3_test_match(sv, .Ryu, .Ken)
	for _ in 0 ..< 3 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	roll_x = s.fighters[0].x
	ssf3_test_step(sv, net.SSF3_INPUT_LEFT | net.SSF3_INPUT_DOWN, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Roll)
	testing.expect(t, abs(s.fighters[0].vx + ssf3_speed(.Ryu) * SSF3_ROLL_SPEED_MULT) < 0.001, "back roll heads away from facing")
	for _ in 0 ..< 3 do ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect(t, s.fighters[0].state == .Roll && s.fighters[0].x < roll_x - 10.0, "the back roll travels left")

	// Jet roll: holding jet during the roll lifts off, keeps rolling and never sticks to
	// the ground; frame.jetting marks the flames.
	ssf3_test_match(sv, .Ryu, .Ken)
	for _ in 0 ..< 3 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Roll)
	jet_x := s.fighters[0].x
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Roll)
	testing.expect(t, !s.fighters[0].grounded && s.fighters[0].y > 0.0, "the jet roll lifts off")
	testing.expect_value(t, s.fighters[0].vy, SSF3_JET_ROLL_LIFT)
	testing.expect(t, s.fighters[0].jetting, "the jet roll is jetting")
	testing.expect(t, ssf3_frame_of(sv).fighters[0].jetting, "the frame carries jetting=true for the jet roll")
	testing.expect(t, s.fighters[0].roll_ticks > 0, "the jet roll keeps its roll timer")
	for _ in 0 ..< 4 do ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect(t, s.fighters[0].state == .Roll && !s.fighters[0].grounded && s.fighters[0].y > 0.0, "the jet roll stays airborne and rolling")
	testing.expect(t, s.fighters[0].jetting && s.fighters[0].x > jet_x, "the jet roll keeps moving and jetting")
	testing.expect_value(t, ssf3_frame_of(sv).fighters[0].state, net.SSF3_Fighter_State.Roll)

	// Hard roll: opposite direction + S + jet cancels the roll and bursts the other way.
	ssf3_test_match(sv, .Ryu, .Ken)
	for _ in 0 ..< 3 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0)
	hard_x := s.fighters[0].x
	ssf3_test_step(sv, net.SSF3_INPUT_LEFT | net.SSF3_INPUT_DOWN, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Roll)
	testing.expect(t, abs(s.fighters[0].vx + ssf3_speed(.Ryu) * SSF3_ROLL_HARD_SPEED_MULT) < 0.001, "the hard roll bursts the other way")
	testing.expect(t, s.fighters[0].jetting && s.fighters[0].grounded, "the hard roll is a grounded jet roll")
	testing.expect(t, s.fighters[0].x < hard_x, "the hard roll already moves the other way")
	testing.expect_value(t, s.fighters[0].roll_ticks, SSF3_ROLL_TICKS - 1)
	for _ in 0 ..< 3 do ssf3_test_step(sv, net.SSF3_INPUT_LEFT | net.SSF3_INPUT_DOWN, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect(t, s.fighters[0].state == .Roll && s.fighters[0].x < hard_x - 5.0 && s.fighters[0].vx < 0.0, "the hard roll continues left")

	// Glide roll: release the opposite direction (still sliding away) then press S: the
	// roll follows the facing, not the old momentum.
	ssf3_test_match(sv, .Ryu, .Ken)
	for _ in 0 ..< 3 do ssf3_test_step(sv, net.SSF3_INPUT_LEFT, 0, 0, 0)
	testing.expect(t, s.fighters[0].vx < 0.0 && !s.fighters[0].facing_left, "sliding away from the opponent while facing them")
	ssf3_test_step(sv, 0, 0, 0, 0)
	glide_x := s.fighters[0].x
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Roll)
	testing.expect(t, abs(s.fighters[0].vx - ssf3_speed(.Ryu) * SSF3_ROLL_SPEED_MULT) < 0.001, "the glide roll goes toward the facing")
	for _ in 0 ..< 3 do ssf3_test_step(sv, 0, 0, 0, 0)
	testing.expect(t, s.fighters[0].state == .Roll && s.fighters[0].x > glide_x, "the glide roll travels toward the opponent")

	// Inverse roll: a mouse-facing flip mid-roll reverses the roll direction.
	ssf3_test_match(sv, .Ryu, .Ken)
	for _ in 0 ..< 3 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0)
	inv_x := s.fighters[0].x
	ssf3_test_step(sv, net.SSF3_INPUT_AIM_LEFT, 0, 0, 0)
	testing.expect(t, s.fighters[0].facing_left, "the mouse aim flipped the facing mid-roll")
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Roll)
	testing.expect(t, abs(s.fighters[0].vx + ssf3_speed(.Ryu) * SSF3_ROLL_SPEED_MULT) < 0.001, "the inverse roll reverses the roll direction")
	testing.expect(t, s.fighters[0].x < inv_x, "the inverse roll travels the other way")
	for _ in 0 ..< 3 do ssf3_test_step(sv, net.SSF3_INPUT_AIM_LEFT, 0, 0, 0)
	testing.expect(t, s.fighters[0].x < inv_x - 10.0, "the inverse roll keeps rolling the other way")

	// During a roll normal attacks, block and secondary are ignored; UP jumps out keeping
	// the roll momentum (also out of a jet roll).
	ssf3_test_match(sv, .Ryu, .Ken)
	for _ in 0 ..< 3 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0)
	ssf3_test_step(sv, 0, net.SSF3_INPUT_LIGHT | net.SSF3_INPUT_HEAVY | net.SSF3_INPUT_BLOCK | net.SSF3_INPUT_SECONDARY, 0, 0)
	testing.expect(t, s.fighters[0].state == .Roll && s.fighters[0].attack == .None && !s.fighters[0].blocking && s.fighters[0].secondary_cd == 0, "a roll cannot attack or block")
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0, net.SSF3_INPUT_JET)
	roll_vx := s.fighters[0].vx
	testing.expect(t, s.fighters[0].state == .Roll && !s.fighters[0].grounded, "jet rolling before jumping out")
	ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Jump)
	testing.expect(t, !s.fighters[0].grounded && s.fighters[0].y > 0.0, "UP cancels the jet roll into a jump")
	testing.expect(t, abs(s.fighters[0].vx - roll_vx) < 0.001, "jumping out keeps the roll/jet momentum")
	testing.expect(t, !s.fighters[0].jetting, "the jump-out itself is not jetting")

	// A jet pressed together with S starts a jet roll from the first tick; with opposite
	// momentum held it is a grounded hard roll straight away.
	ssf3_test_match(sv, .Ryu, .Ken)
	for _ in 0 ..< 3 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_DOWN, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect(t, s.fighters[0].state == .Roll && !s.fighters[0].grounded && s.fighters[0].y > 0.0, "S+jet starts a jet roll on the first tick")
	testing.expect(t, s.fighters[0].jetting && abs(s.fighters[0].vx - ssf3_speed(.Ryu) * SSF3_ROLL_SPEED_MULT) < 0.001, "the same-tick jet roll bursts and jets")
	ssf3_test_match(sv, .Ryu, .Ken)
	for _ in 0 ..< 3 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_LEFT | net.SSF3_INPUT_DOWN, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect(t, s.fighters[0].state == .Roll && s.fighters[0].grounded, "opposite momentum + S+dir+jet is a grounded hard roll")
	testing.expect(t, s.fighters[0].jetting && abs(s.fighters[0].vx + ssf3_speed(.Ryu) * SSF3_ROLL_HARD_SPEED_MULT) < 0.001, "the same-tick hard roll bursts the other way")

	// Jumping out of a jet roll while still holding the jet keeps thrusting in Jump; it
	// does not accidentally start a fresh air move.
	ssf3_test_match(sv, .Ryu, .Ken)
	for _ in 0 ..< 3 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_DOWN, 0, 0, 0, net.SSF3_INPUT_JET)
	ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Jump)
	ssf3_test_step(sv, 0, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect(t, s.fighters[0].state == .Jump && s.fighters[0].jetting, "holding jet after jumping out of a jet roll just thrusts in Jump")
}

// Soldat flat-ground movement 2: jet in the air — backflip (late, mini, reverse, held
// thrust, no inverse landing), semi-cannonball (higher arc), cannonball (low pop, mouse-aim
// dependent inverse/regular), reverse cannonball and backjump cannonball.
@(test)
ssf3_sim_jet_air :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer free(sv)
	s := &sv.gather.ssf3

	// Late backflip: jump moving opposite facing (backjump), keep W held, press jet after
	// several air ticks. It lifts and goes back, and holding the jet adds upward momentum.
	ssf3_test_match(sv, .Ryu, .Ken)
	s.fighters[0].x = 1000.0
	s.fighters[1].x = 1600.0
	ssf3_test_step(sv, net.SSF3_INPUT_LEFT | net.SSF3_INPUT_UP, 0, 0, 0) // backjump
	for _ in 0 ..< 8 do ssf3_test_step(sv, net.SSF3_INPUT_LEFT | net.SSF3_INPUT_UP, 0, 0, 0)
	testing.expect(t, !s.fighters[0].grounded && s.fighters[0].state == .Jump, "airborne before the backflip")
	ssf3_test_step(sv, net.SSF3_INPUT_LEFT | net.SSF3_INPUT_UP, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Cannon)
	testing.expect_value(t, s.fighters[0].air_mode, SSF3_Air_Mode.Backflip)
	testing.expect_value(t, s.fighters[0].vx, -SSF3_BACKFLIP_SPEED)
	testing.expect_value(t, s.fighters[0].vy, SSF3_BACKFLIP_LIFT)
	testing.expect(t, s.fighters[0].jetting && ssf3_frame_of(sv).fighters[0].jetting, "the backflip jets")
	testing.expect_value(t, s.fighters[0].cannon_ticks, SSF3_CANNON_MAX_TICKS)
	backflip_y := s.fighters[0].y
	for _ in 0 ..< 4 do ssf3_test_step(sv, net.SSF3_INPUT_LEFT | net.SSF3_INPUT_UP, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect(t, s.fighters[0].state == .Cannon && s.fighters[0].vy > SSF3_BACKFLIP_LIFT, "holding the jet during the backflip increases upward momentum")
	testing.expect(t, s.fighters[0].y > backflip_y, "the held backflip rises")
	testing.expect(t, s.fighters[0].x < 1000.0, "the backflip travels backward")
	// Let it land: a backflip gets no inverse bonus or flash.
	for _ in 0 ..< 120 {
		if s.fighters[0].grounded do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect(t, s.fighters[0].grounded && s.fighters[0].state == .Idle, "the backflip lands")
	testing.expect_value(t, s.fighters[0].inverse_ticks, 0)
	testing.expect_value(t, ssf3_frame_of(sv).fighters[0].inverse, false)

	// Jump and jet pressed together from the ground: the jump takes off, then the held jet
	// fires on the first air tick as a mini backflip when W+opposite direction are held.
	ssf3_test_match(sv, .Ryu, .Ken)
	s.fighters[0].x = 1000.0
	s.fighters[1].x = 1600.0
	ssf3_test_step(sv, net.SSF3_INPUT_LEFT | net.SSF3_INPUT_UP, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Jump)
	ssf3_test_step(sv, net.SSF3_INPUT_LEFT | net.SSF3_INPUT_UP, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Cannon)
	testing.expect_value(t, s.fighters[0].air_mode, SSF3_Air_Mode.Backflip)
	testing.expect_value(t, s.fighters[0].vy, SSF3_BACKFLIP_MINI_LIFT)
	testing.expect(t, s.fighters[0].jetting, "the same-tick jump+jet backflip jets")

	// Mini backflip: jet pressed at the very start of the jump cuts the rise and back speed.
	ssf3_test_match(sv, .Ryu, .Ken)
	s.fighters[0].x = 1000.0
	s.fighters[1].x = 1600.0
	ssf3_test_step(sv, net.SSF3_INPUT_LEFT | net.SSF3_INPUT_UP, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_LEFT | net.SSF3_INPUT_UP, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Cannon)
	testing.expect_value(t, s.fighters[0].air_mode, SSF3_Air_Mode.Backflip)
	testing.expect_value(t, s.fighters[0].vy, SSF3_BACKFLIP_MINI_LIFT)
	testing.expect(t, abs(s.fighters[0].vx + SSF3_BACKFLIP_SPEED * SSF3_BACKFLIP_MINI_MULT) < 0.001, "the mini backflip uses the shorter back speed")
	testing.expect(t, s.fighters[0].jetting, "the mini backflip jets")
	for _ in 0 ..< 100 {
		if s.fighters[0].grounded do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect(t, s.fighters[0].grounded && s.fighters[0].inverse_ticks == 0, "the mini backflip lands without inverse")

	// Reverse backflip: jump forward, then change direction in the air and press jet with W
	// still held (moving opposite facing now).
	ssf3_test_match(sv, .Ryu, .Ken)
	s.fighters[0].x = 1000.0
	s.fighters[1].x = 1600.0
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_UP, 0, 0, 0) // forward side jump
	for _ in 0 ..< 6 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_UP, 0, 0, 0)
	testing.expect(t, s.fighters[0].vx > 0.0, "moving forward before the reverse backflip")
	ssf3_test_step(sv, net.SSF3_INPUT_LEFT | net.SSF3_INPUT_UP, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Cannon)
	testing.expect_value(t, s.fighters[0].air_mode, SSF3_Air_Mode.Backflip)
	testing.expect_value(t, s.fighters[0].vx, -SSF3_BACKFLIP_SPEED)
	testing.expect(t, s.fighters[0].vy >= SSF3_BACKFLIP_LIFT, "the reverse backflip gets the normal lift")

	// Semi-cannonball: jet while W is still held (not a backflip) gives a higher arc and a
	// smaller horizontal burst than the cannonball; landing facing the movement is inverse.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	for _ in 0 ..< 12 do ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Cannon)
	testing.expect_value(t, s.fighters[0].air_mode, SSF3_Air_Mode.Semi)
	testing.expect_value(t, s.fighters[0].vy, SSF3_SEMI_POP)
	testing.expect(t, abs(s.fighters[0].vx - ssf3_speed(.Ryu) * SSF3_SEMI_SPEED_MULT) < 0.001, "the semi bursts at 1.5x run speed")
	testing.expect(t, s.fighters[0].jetting, "the semi-cannonball jets on its trigger")
	testing.expect(t, SSF3_SEMI_POP > SSF3_CANNON_POP, "the semi-cannonball arc is higher than the cannonball pop")
	for _ in 0 ..< 120 {
		if s.fighters[0].grounded do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect(t, s.fighters[0].grounded, "the semi-cannonball lands")
	testing.expect_value(t, s.fighters[0].inverse_ticks, SSF3_INVERSE_FLASH_TICKS)
	testing.expect(t, ssf3_frame_of(sv).fighters[0].inverse, "a forward-facing semi landing is inverse")

	// Cannonball: W released, fresh jet gives the low pop and 2.2x burst. With the mouse
	// aiming away from the movement, the landing is regular (no inverse).
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	for _ in 0 ..< 10 do ssf3_test_step(sv, 0, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_LEFT | net.SSF3_INPUT_AIM_RIGHT, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Cannon)
	testing.expect_value(t, s.fighters[0].air_mode, SSF3_Air_Mode.Cannon)
	testing.expect_value(t, s.fighters[0].vy, SSF3_CANNON_POP)
	testing.expect(t, abs(s.fighters[0].vx + ssf3_speed(.Ryu) * SSF3_CANNON_SPEED_MULT) < 0.001, "the cannonball bursts at 2.2x run speed")
	testing.expect_value(t, s.fighters[0].cannon_ticks, SSF3_CANNON_MAX_TICKS)
	testing.expect_value(t, ssf3_frame_of(sv).fighters[0].timer, u16(SSF3_CANNON_MAX_TICKS))
	testing.expect(t, !s.fighters[0].facing_left, "aim-right keeps the facing away from the leftward cannonball")
	for _ in 0 ..< 80 {
		if s.fighters[0].grounded do break
		ssf3_test_step(sv, net.SSF3_INPUT_AIM_RIGHT, 0, 0, 0)
	}
	testing.expect(t, s.fighters[0].grounded, "the aim-away cannonball lands")
	testing.expect_value(t, s.fighters[0].inverse_ticks, 0)
	testing.expect_value(t, ssf3_frame_of(sv).fighters[0].inverse, false)

	// Mouse aim toward the movement: leftward cannonball with AIM_LEFT held lands facing
	// its movement direction, so it is inverse (x1.07, +5 step, 18-tick flash).
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	for _ in 0 ..< 10 do ssf3_test_step(sv, 0, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_LEFT | net.SSF3_INPUT_AIM_LEFT, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect(t, s.fighters[0].facing_left, "aim-left faces the leftward cannonball")
	testing.expect(t, s.fighters[0].vx < 0.0, "the cannonball moves left")
	for _ in 0 ..< 80 {
		if s.fighters[0].grounded do break
		ssf3_test_step(sv, net.SSF3_INPUT_AIM_LEFT, 0, 0, 0)
	}
	testing.expect(t, s.fighters[0].grounded, "the aim-left cannonball lands")
	testing.expect_value(t, s.fighters[0].inverse_ticks, SSF3_INVERSE_FLASH_TICKS)
	testing.expect(t, ssf3_frame_of(sv).fighters[0].inverse, "aiming along the movement gives the inverse landing")

	// Reverse cannonball: switch direction before the jet, and again with a second fresh
	// jet press mid-flight. Both head the new way with the cannonball pop.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_UP, 0, 0, 0)
	for _ in 0 ..< 2 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_LEFT, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Cannon)
	testing.expect_value(t, s.fighters[0].air_mode, SSF3_Air_Mode.Cannon)
	testing.expect(t, abs(s.fighters[0].vx + ssf3_speed(.Ryu) * SSF3_CANNON_SPEED_MULT) < 0.001, "switching direction before the jet reverses the cannonball")

	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	for _ in 0 ..< 10 do ssf3_test_step(sv, 0, 0, 0, 0)
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect(t, s.fighters[0].state == .Cannon && s.fighters[0].vx > 0.0, "the first cannonball heads right")
	ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, 0, 0) // release the jet, still coasting
	ssf3_test_step(sv, net.SSF3_INPUT_LEFT, 0, 0, 0) // switch direction in the air
	ssf3_test_step(sv, net.SSF3_INPUT_LEFT, 0, 0, 0, net.SSF3_INPUT_JET) // fresh jet the other way
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Cannon)
	testing.expect_value(t, s.fighters[0].air_mode, SSF3_Air_Mode.Cannon)
	testing.expect(t, abs(s.fighters[0].vx + ssf3_speed(.Ryu) * SSF3_CANNON_SPEED_MULT) < 0.001, "a second fresh jet reverses the cannonball")
	testing.expect_value(t, s.fighters[0].cannon_ticks, SSF3_CANNON_MAX_TICKS)
	testing.expect_value(t, s.fighters[0].vy, SSF3_CANNON_POP)
	for _ in 0 ..< 80 {
		if s.fighters[0].grounded do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect(t, s.fighters[0].grounded && s.fighters[0].inverse_ticks == 0, "the reversed cannonball lands facing away (regular)")

	// Backjump cannonball: jump back with W (backjump), release W and press jet to burst
	// further backward; the landing faces the opponent so it is regular.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_step(sv, net.SSF3_INPUT_LEFT | net.SSF3_INPUT_UP, 0, 0, 0)
	testing.expect(t, s.fighters[0].vx < 0.0, "the backjump heads backward")
	for _ in 0 ..< 3 do ssf3_test_step(sv, net.SSF3_INPUT_LEFT, 0, 0, 0)
	backjump_x := s.fighters[0].x
	ssf3_test_step(sv, net.SSF3_INPUT_LEFT, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Cannon)
	testing.expect_value(t, s.fighters[0].air_mode, SSF3_Air_Mode.Cannon)
	testing.expect(t, abs(s.fighters[0].vx + ssf3_speed(.Ryu) * SSF3_CANNON_SPEED_MULT) < 0.001, "the backjump cannonball bursts backward")
	testing.expect_value(t, s.fighters[0].vy, SSF3_CANNON_POP)
	for _ in 0 ..< 80 {
		if s.fighters[0].grounded do break
		ssf3_test_step(sv, 0, 0, 0, 0)
	}
	testing.expect(t, s.fighters[0].grounded && s.fighters[0].x < backjump_x, "the backjump cannonball covers ground backward")
	testing.expect_value(t, s.fighters[0].inverse_ticks, 0)
	testing.expect(t, !ssf3_frame_of(sv).fighters[0].inverse, "the backjump cannonball landing is regular")
}

// Soldat flat-ground movement 3: prone (X) toggle, slow crawl, standing/jumping/attacking
// out of prone, superman glide (prone + jet), slower fall, backward superman, hit cancels
// prone, jet with no fuel forever, and practice with the idle dummy unaffected.
@(test)
ssf3_sim_jet_prone_no_fuel :: proc(t: ^testing.T) {
	sv := ssf3_test_server()
	defer free(sv)
	s := &sv.gather.ssf3

	// Prone toggle: X lays down, A/D crawls slowly, and the state/frame say Prone.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_step(sv, 0, 0, 0, 0, net.SSF3_INPUT_PRONE)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Prone)
	testing.expect(t, s.fighters[0].grounded && s.fighters[0].y == 0.0 && !s.fighters[0].jetting, "prone lies on the ground without jetting")
	testing.expect(t, s.fighters[0].attack == .None && !s.fighters[0].blocking, "prone is not attacking or blocking")
	prone_frame := ssf3_frame_of(sv).fighters[0]
	testing.expect_value(t, prone_frame.state, net.SSF3_Fighter_State.Prone)
	testing.expect_value(t, prone_frame.timer, u16(0))
	testing.expect_value(t, prone_frame.jetting, false)
	prone_x := s.fighters[0].x
	for _ in 0 ..< 5 do ssf3_test_step(sv, net.SSF3_INPUT_LEFT, 0, 0, 0, net.SSF3_INPUT_PRONE)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Prone)
	testing.expect(t, s.fighters[0].x < prone_x - 5.0, "prone crawls left")
	testing.expect_value(t, s.fighters[0].vx, -SSF3_PRONE_CRAWL_SPEED)
	testing.expect(t, abs(s.fighters[0].vx) < ssf3_speed(.Ryu), "the crawl is slower than running")

	// Fresh X while prone stands back up.
	ssf3_test_step(sv, 0, 0, 0, 0, 0)
	ssf3_test_step(sv, 0, 0, 0, 0, net.SSF3_INPUT_PRONE)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Idle)
	testing.expect(t, s.fighters[0].grounded, "standing up is grounded")

	// Jump out of prone.
	ssf3_test_step(sv, 0, 0, 0, 0, 0)
	ssf3_test_step(sv, 0, 0, 0, 0, net.SSF3_INPUT_PRONE) // lay down
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Prone)
	ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Jump)
	testing.expect(t, !s.fighters[0].grounded, "a fresh jump stands up and leaves the ground")
	for _ in 0 ..< 80 {
		if s.fighters[0].grounded do break
		ssf3_test_step(sv, 0, 0, 0, 0, 0)
	}

	// Attacks cancel prone into the standing attack.
	ssf3_test_step(sv, 0, 0, 0, 0, 0)
	ssf3_test_step(sv, 0, 0, 0, 0, net.SSF3_INPUT_PRONE)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Prone)
	ssf3_test_step(sv, 0, net.SSF3_INPUT_LIGHT, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Attack)
	testing.expect_value(t, s.fighters[0].attack, net.SSF3_Attack.Light)
	testing.expect(t, s.fighters[0].grounded, "an attack from prone stands on the ground")

	// Superman: prone + jet lifts off into a horizontal glide with slower fall, marked
	// Prone + jetting, no fuel.
	ssf3_test_match(sv, .Ryu, .Ken)
	s.fighters[0].x = 400.0
	s.fighters[1].x = 1600.0
	ssf3_test_step(sv, 0, 0, 0, 0, net.SSF3_INPUT_PRONE)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Prone)
	ssf3_test_step(sv, 0, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Prone)
	testing.expect(t, !s.fighters[0].grounded && s.fighters[0].y > 0.0, "prone+jet lifts into the superman")
	testing.expect(t, s.fighters[0].jetting && ssf3_frame_of(sv).fighters[0].jetting, "the superman is jetting")
	testing.expect(t, abs(s.fighters[0].vx - SSF3_SUPERMAN_SPEED) < 0.001, "the superman glides at superman speed toward the facing")
	testing.expect_value(t, ssf3_frame_of(sv).fighters[0].state, net.SSF3_Fighter_State.Prone)
	testing.expect_value(t, ssf3_frame_of(sv).fighters[0].timer, u16(0))
	super_x := s.fighters[0].x
	super_max_y := s.fighters[0].y
	for _ in 0 ..< 20 {
		ssf3_test_step(sv, 0, 0, 0, 0, net.SSF3_INPUT_JET)
		super_max_y = max(super_max_y, s.fighters[0].y)
		if s.fighters[0].grounded do break
	}
	testing.expect(t, s.fighters[0].state == .Prone && !s.fighters[0].grounded, "the superman stays prone and airborne while jetting")
	testing.expect(t, s.fighters[0].jetting, "the held superman keeps jetting")
	testing.expect(t, s.fighters[0].x > super_x + 100.0, "the superman glides horizontally")
	testing.expect(t, super_max_y > 10.0, "the superman rises off the ground")
	for _ in 0 ..< 60 do ssf3_test_step(sv, 0, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect(t, s.fighters[0].state == .Prone && !s.fighters[0].grounded && s.fighters[0].jetting && s.fighters[0].y > 0.0, "the held superman skims the floor without landing")

	// Slower fall: even with a strong downward velocity the held superman is clamped to a
	// gentle descent (SUPERMAN_MAX_FALL), much slower than normal gravity.
	s.fighters[0].x = 400.0
	s.fighters[0].y = 100.0
	s.fighters[0].vy = -5.0
	s.fighters[0].grounded = false
	s.fighters[0].state = .Prone
	s.fighters[0].prone_superman = true
	ssf3_test_step(sv, 0, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect_value(t, s.fighters[0].vy, -SSF3_SUPERMAN_MAX_FALL)
	testing.expect(t, abs(s.fighters[0].y - (100.0 - SSF3_SUPERMAN_MAX_FALL)) < 0.001, "the superman falls only at the capped gentle speed")
	testing.expect(t, s.fighters[0].state == .Prone && s.fighters[0].jetting && !s.fighters[0].grounded, "still gliding while jetting")

	// Releasing the jet in the air stands up (state Jump); it is no longer superman.
	ssf3_test_step(sv, 0, 0, 0, 0, 0)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Jump)
	testing.expect(t, !s.fighters[0].jetting && !s.fighters[0].prone_superman, "releasing the jet stands up out of the superman")

	// Prone in the air (jump, X, then jet) also turns into the superman; backward superman
	// holds the opposite direction.
	ssf3_test_match(sv, .Ryu, .Ken)
	s.fighters[0].x = 1000.0
	s.fighters[1].x = 1600.0
	ssf3_test_step(sv, net.SSF3_INPUT_UP, 0, 0, 0)
	ssf3_test_step(sv, 0, 0, 0, 0, net.SSF3_INPUT_PRONE)
	testing.expect(t, s.fighters[0].state == .Prone && !s.fighters[0].grounded && !s.fighters[0].jetting, "X in the air goes prone and falls")
	ssf3_test_step(sv, net.SSF3_INPUT_LEFT, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect(t, s.fighters[0].state == .Prone && s.fighters[0].jetting && !s.fighters[0].grounded, "jet while prone in the air glides")
	testing.expect(t, abs(s.fighters[0].vx + SSF3_SUPERMAN_SPEED) < 0.001, "the backward superman glides away from the facing")
	testing.expect(t, s.fighters[0].y > 0.0, "the airborne prone superman stays up")

	// A hit cancels prone into hitstun (lying down cannot block or ignore being hit).
	ssf3_test_match(sv, .Ryu, .Ken)
	s.fighters[0].x = 400.0
	s.fighters[1].x = 450.0
	ssf3_test_step(sv, 0, 0, 0, 0, net.SSF3_INPUT_PRONE)
	testing.expect_value(t, s.fighters[0].state, net.SSF3_Fighter_State.Prone)
	ssf3_test_step(sv, 0, 0, 0, net.SSF3_INPUT_LIGHT, 0, 0)
	for _ in 0 ..< 12 {
		if s.fighters[0].hitstun > 0 do break
		ssf3_test_step(sv, 0, 0, 0, 0, 0, 0)
	}
	testing.expect(t, s.fighters[0].hitstun > 0 && s.fighters[0].state == .Hit, "a hit cancels prone into hitstun")
	testing.expect_value(t, s.fighters[0].health, i32(96)) // Ken's light is 4

	// No fuel: holding the jet alone from the ground lifts and keeps thrusting forever
	// (no fuel meter, no exhaustion), with jetting true on the frames.
	ssf3_test_match(sv, .Ryu, .Ken)
	ssf3_test_step(sv, 0, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect(t, !s.fighters[0].grounded && s.fighters[0].y > 0.0 && s.fighters[0].jetting, "holding jet on the ground lifts off")
	for _ in 0 ..< 300 do ssf3_test_step(sv, 0, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect(t, s.fighters[0].state == .Jump, "infinite jet stays in the air jump state")
	testing.expect(t, !s.fighters[0].grounded && s.fighters[0].y > 100.0, "the fuel-less jet keeps climbing after 300 ticks")
	testing.expect(t, s.fighters[0].jetting && ssf3_frame_of(sv).fighters[0].jetting, "the fuel-less jet still flames after 300 ticks")
	testing.expect(t, ssf3_frame_of(sv).fighters[0].state == .Jump, "the frames carry the jetting jump")

	// Practice: the champion can jet and flip against the Training Dummy; the dummy stays
	// idle, takes no part, and the practice clock stays full.
	ssf3_test_lobby(sv, 0, .Ryu)
	ssf3_practice_action(sv, 0, .Ryu)
	s.timer = 1
	ssf3_tick(sv)
	testing.expect(t, s.practice && s.phase == .Fighting, "practice is fighting")
	dummy_x := s.fighters[1].x
	for _ in 0 ..< 60 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT | net.SSF3_INPUT_UP, 0, 0, 0, net.SSF3_INPUT_JET)
	testing.expect(t, s.fighters[1].x == dummy_x && s.fighters[1].state == .Idle && s.fighters[1].health == 100 && !s.fighters[1].jetting, "the dummy stays idle and untouched while the champion jets")
	testing.expect(t, s.practice && s.phase == .Fighting && s.timer == u16(SSF3_ROUND_SECONDS * game.TICK_RATE), "practice keeps its full clock")
	testing.expect(t, s.fighters[0].x > SSF3_START_X_0 && s.fighters[0].y > 0.0, "the champion moves and jettisons in practice")
}

// Jet/prone input bits and frame.jetting over real sockets: the extra byte reaches the
// simulation, a cannonball is seen as Cannon + jetting and then coasts with jetting=false,
// and Prone + jet becomes the Prone superman.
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

	// Jump, release W, then press fresh jet: a cannonball with jetting=true on the wire.
	gtest_ssf3_input(p1, net.SSF3_INPUT_UP)
	gtest_pump(sv, live[:], 2)
	testing.expect(t, !sv.gather.ssf3.fighters[0].grounded, "the jump leaves the ground")
	gtest_ssf3_input(p1, 0)
	gtest_pump(sv, live[:], 8)
	gtest_ssf3_input(p1, 0, 0, net.SSF3_INPUT_JET)
	gtest_pump(sv, live[:], 2)
	f := &sv.gather.ssf3.fighters[0]
	testing.expect_value(t, f.state, net.SSF3_Fighter_State.Cannon)
	testing.expect_value(t, f.air_mode, SSF3_Air_Mode.Cannon)
	testing.expect(t, f.jetting, "the fresh jet bit starts a jetting cannonball")
	testing.expect(t, ssf3_frame_of(sv).fighters[0].jetting, "the server frame says jetting")
	gtest_pump(sv, live[:], 2)
	testing.expect(t, p1.ssf3_frame.fighters[0].state == .Cannon && p1.ssf3_frame.fighters[0].jetting, "P1's client frame sees Cannon + jetting")
	testing.expect(t, p2.ssf3_frame.fighters[0].state == .Cannon && p2.ssf3_frame.fighters[0].jetting, "the spectator frame sees Cannon + jetting")

	// Releasing the jet coasts with jetting=false and still in Cannon.
	gtest_ssf3_input(p1, 0, 0, 0)
	gtest_pump(sv, live[:], 3)
	testing.expect_value(t, f.state, net.SSF3_Fighter_State.Cannon)
	testing.expect(t, !f.jetting, "coasting after the jet release is not jetting")
	testing.expect(t, p1.ssf3_frame.fighters[0].state == .Cannon && !p1.ssf3_frame.fighters[0].jetting, "the client sees a coasting Cannon without flames")

	for _ in 0 ..< 100 {
		gtest_pump(sv, live[:], 1)
		if f.grounded do break
	}
	testing.expect(t, f.grounded, "the cannonball lands")
	gtest_pump(sv, live[:], 3)

	// Prone via the extra bit, then prone+jet for the superman: Prone + jetting frames.
	gtest_ssf3_input(p1, 0, 0, net.SSF3_INPUT_PRONE)
	gtest_pump(sv, live[:], 2)
	testing.expect_value(t, f.state, net.SSF3_Fighter_State.Prone)
	testing.expect(t, !f.jetting, "lying down without jet is not jetting")
	testing.expect_value(t, p1.ssf3_frame.fighters[0].state, net.SSF3_Fighter_State.Prone)
	testing.expect_value(t, p1.ssf3_frame.fighters[0].jetting, false)
	gtest_ssf3_input(p1, 0, 0, net.SSF3_INPUT_PRONE | net.SSF3_INPUT_JET)
	gtest_pump(sv, live[:], 4)
	testing.expect(t, f.state == .Prone && f.jetting && !f.grounded && f.y > 0.0, "prone+jet extra bits produce the superman")
	testing.expect(t, p1.ssf3_frame.fighters[0].state == .Prone && p1.ssf3_frame.fighters[0].jetting, "the client sees Prone + jetting for the superman")
	testing.expect(t, p2.ssf3_frame.fighters[0].state == .Prone && p2.ssf3_frame.fighters[0].jetting, "the spectator sees Prone + jetting for the superman")
	testing.expect(t, p2.ssf3_frame.fighters[1].state == .Idle && !p2.ssf3_frame.fighters[1].jetting, "the idle opponent is untouched")
}
