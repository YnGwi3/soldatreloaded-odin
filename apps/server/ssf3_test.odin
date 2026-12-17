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

ssf3_test_step :: proc(sv: ^Server, dir0, btn0, dir1, btn1: u8) {
	s := &sv.gather.ssf3
	s.fighters[0].input = {dir = dir0, buttons = btn0}
	s.fighters[1].input = {dir = dir1, buttons = btn1}
	ssf3_tick(sv)
}

ssf3_test_ready_pair :: proc(s: ^SSF3) {
	s.fighters[0].x = 400.0
	s.fighters[1].x = 450.0
	for i in 0 ..< 2 {
		f := &s.fighters[i]
		f.y = 0.0
		f.vy = 0.0
		f.grounded = true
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
	defer free(sv)
	ssf3_test_match(sv, .Ryu, .Ken)
	s := &sv.gather.ssf3
	testing.expect_value(t, s.phase, net.SSF3_Phase.Fighting)
	testing.expect_value(t, s.timer, u16(SSF3_ROUND_SECONDS * game.TICK_RATE))
	testing.expect_value(t, s.fighters[0].x, f32(300.0))
	testing.expect_value(t, s.fighters[1].x, f32(700.0))

	// Walking in either direction moves each fighter.
	for _ in 0 ..< 5 do ssf3_test_step(sv, net.SSF3_INPUT_RIGHT, 0, net.SSF3_INPUT_LEFT, 0)
	testing.expect(t, s.fighters[0].x > 300.0 && s.fighters[0].state == .Walk, "P1 walks right")
	testing.expect(t, s.fighters[1].x < 700.0 && s.fighters[1].state == .Walk, "P2 walks left")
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

	// Crouch: holding down crouches and does not walk.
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
	for _ in 0 ..< 80 {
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
	for _ in 0 ..< 120 {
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
