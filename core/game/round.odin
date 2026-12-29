package game

import sa "core:container/small_array"

import res "../resources"

// A round: one map, capture the flag, teamless deathmatch, or a run race, played from
// the start until the scoreboard has stood. The clock, the captures (CTF only), and the
// end: at the capture limit in CTF, or when the clock runs out. A run round has no
// winning score or clock: it lasts until the host changes the map. Updated where the game
// has authority; a client learns its round from the snapshots.

ROUND_END_TICKS :: 5 * TICK_RATE + 20 // the scores stand this long before the next round

Round :: struct {
	phase:     Round_Phase,
	time_left: i32, // ticks; stands while paused and once ended
	captures:  [res.Team]i32,
}

Round_Phase :: union #no_nil {
	Playing,
	Paused,
	Ended,
}

Playing :: struct {}

Paused :: struct {}

Ended :: struct {
	winner:    res.Team, // .None for a draw
	countdown: i32,      // ticks the scores still stand
}

// ---------------------------------------------------------------------------------
// A round's life

// A round about to start: no captures, the clock full. A deathmatch keeps its own clock
// (five minutes by default, or the server's configured Deathmatch time); capture the flag
// keeps the server's limit.
round_init :: proc(settings: ^Game_Settings) -> Round {
	return {phase = Playing{}, time_left = settings.deathmatch_time_limit if settings.mode == .Deathmatch else settings.time_limit}
}

// Every tick, after the world's: the soldiers' lives, this tick's captures, the clock,
// and the end at the limit. The scoreboard's countdown once ended.
round_update :: proc(round: ^Round, settings: ^Game_Settings, world: ^World, resources: ^Resources, out: ^Tick_Output) {
	switch &phase in round.phase {
	case Paused:
		return
	case Ended:
		phase.countdown = max(phase.countdown - 1, 0)
		return
	case Playing:
	}

	judge_lives(world, resources, out)

	// A run race has no winning score and no clock of its own: the course is the game,
	// and the host changes the map when the players have had enough.
	if mode_is_run(settings.mode) do return

	won := false
	if settings.mode == .CTF {
		for ruling in sa.slice(&out.rulings) {
			if capture, is_capture := ruling.(Flag_Capture); is_capture {
				round.captures[world.soldiers[capture.soldier].team] += 1
			}
		}
		won = round.captures[.Alpha] >= settings.capture_limit || round.captures[.Bravo] >= settings.capture_limit
	}

	round.time_left -= 1
	if won || round.time_left <= 0 {
		round_stop(round)
	}
}

// Ends the round now: the scores stand for ROUND_END_TICKS, the world frozen. At the
// limit, and for the server's `nextmap` and a map vote passed.
round_stop :: proc(round: ^Round) {
	round_stop_with_winner(round, round_leader(round))
}

// Ends the round now with a chosen winner, for a gather map forfeit: the scores still
// stand for ROUND_END_TICKS, but the winner is not necessarily the capture leader.
round_stop_with_winner :: proc(round: ^Round, winner: res.Team) {
	if _, ended := round.phase.(Ended); ended {
		return
	}
	round.phase = Ended{winner = winner, countdown = ROUND_END_TICKS}
}

// The round has ended and its scores have stood long enough: time for the next.
round_over :: proc(round: ^Round) -> bool {
	ended, is_ended := round.phase.(Ended)
	return is_ended && ended.countdown == 0
}

// Whether the round stands still: paused, or over.
round_standing :: proc(round: ^Round) -> bool {
	_, playing := round.phase.(Playing)
	return !playing
}

// Freezes or resumes the round; an ended one is left alone. True if it changed.
round_pause :: proc(round: ^Round, paused: bool) -> bool {
	#partial switch _ in round.phase {
	case Playing:
		if paused {
			round.phase = Paused{}
			return true
		}
	case Paused:
		if !paused {
			round.phase = Playing{}
			return true
		}
	}
	return false
}

// ---------------------------------------------------------------------------------
// Questions about a round

// The team ahead in captures; .None for a draw.
round_leader :: proc(round: ^Round) -> res.Team {
	switch {
	case round.captures[.Alpha] > round.captures[.Bravo]: return .Alpha
	case round.captures[.Bravo] > round.captures[.Alpha]: return .Bravo
	}
	return .None
}

// What the round decides that the world plays by.
round_rules :: proc(round: ^Round, settings: ^Game_Settings) -> Rules {
	_, playing := round.phase.(Playing)
	run := mode_is_run(settings.mode)
	return {
		frozen           = !playing,
		flags            = settings.mode == .CTF && !run,
		run              = run,
		run_rope         = settings.mode == .Rope_Run,
		force_rope       = settings.mode == .Rope_Run,
		pickups          = !run,
		kits_collide     = settings.kits_collide,
		guns_collide     = settings.guns_collide,
		respawn_time     = 0 if run else settings.respawn_time,
		respawn_min_wave = 0 if run else settings.respawn_min_wave,
		respawn_max_wave = 0 if run else settings.respawn_max_wave,
		max_grenades     = 0 if run else settings.max_grenades,
		rope             = settings.mode == .Rope_Run || (settings.rope && !run),
		downroll         = settings.downroll,
		guns_off         = run_all_guns_off() if run else settings.guns_off,
		medikit_cooldown = settings.medikit_cooldown * TICK_RATE,
	}
}
