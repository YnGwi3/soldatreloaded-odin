package game

import res "../resources"
import "../utils"

// The run race: a round's ordinary world with a course to pass against the clock. The
// course is loaded with the map; the spawn rule places every runner on its first point,
// and this state follows each runner through the ordered points. It adds no physics: it
// reads where the simulation already put the soldier, exactly as a flag capture reads
// who carries a flag.
//
// Every machine with the route can follow the course for its HUD; only the authority
// keeps finished runs for reporting, and places a finisher back at the start.

Run_Finish :: struct {
	ticks: i32, // the finished run's time
}

Run_Runner :: struct {
	active:     bool,
	elapsed:    i32,      // ticks since this run began, not counting paused ticks
	next:       int,      // the point ahead; 1 is the first checkpoint
	last_pos:   utils.Vec2,
	last_ticks: i32,      // the last finished run, kept for the HUD
	last_tick:  u32,
	has_last:   bool,
	life:       u8,       // the soldier's life this run belongs to; a new life restarts it
}

Run_State :: struct {
	route:     res.Run_Route,
	has_route: bool,
	runners:   [MAX_PLAYERS]Run_Runner,
	pending:   [MAX_PLAYERS]Maybe(Run_Finish), // finishes the host has yet to report
}

// Every weapon off, for both run modes: the fists alone would still be a weapon in the
// loadout, so the whole set is off rather than a list that could miss a new gun.
run_all_guns_off :: proc() -> res.Weapon_Set {
	off: res.Weapon_Set
	for weapon in res.Weapon do off += {weapon}
	return off
}

// A route's mode name in its file name: run/rope.
run_route_mode_name :: proc(mode: Game_Mode) -> string {
	return "rope" if mode == .Rope_Run else "run"
}

run_state_reset :: proc(run: ^Run_State) {
	run.runners = {}
	run.pending = {}
}

run_state_destroy :: proc(run: ^Run_State) {
	res.run_route_destroy(&run.route)
	run^ = {}
}

// Whether the segment a-b passes within `radius` of `point`, as a checkpoint is passed.
// A runner fast enough to jump over a checkpoint between two ticks still passes it.
run_passes :: proc(point, a, b: utils.Vec2, radius: f32) -> bool {
	dx, dy := b.x - a.x, b.y - a.y
	length2 := dx * dx + dy * dy
	t := f32(0)
	if length2 > 0 {
		t = clamp(((point.x - a.x) * dx + (point.y - a.y) * dy) / length2, 0, 1)
	}
	px := a.x + t * dx - point.x
	py := a.y + t * dy - point.y
	return px * px + py * py <= radius * radius
}

// A run finish is taken once, by the host that reports it.
run_take_finish :: proc(run: ^Run_State, slot: Soldier_Id) -> (finish: Run_Finish, ok: bool) {
	finish, ok = run.pending[slot].?
	if ok do run.pending[slot] = nil
	return
}

// One tick of the course, after the world moved. `game.world.rules.run` is false for
// every other mode, which makes this a no-op there.
run_update :: proc(game: ^Game) {
	run := &game.run
	if !game.world.rules.run || !run.has_route do return
	if game.world.rules.frozen do return // a paused or ended round's clock stands still
	if len(run.route.points) < 2 do return

	for &soldier, i in game.world.soldiers {
		runner := &run.runners[i]
		alive := soldier.active && soldier.team != .Spectator && !soldier.vitals.dead
		if !alive {
			runner.active = false
			continue
		}
		if !runner.active {
			runner.active = true
			runner.elapsed = 0
			runner.next = 1
			runner.last_pos = soldier.body.pos
			runner.life = soldier.vitals.life
			continue
		}
		// A placement that didn't go through death (out of bounds, a script, a host's
		// respawn) is a fresh life at the start, so it starts the timer again.
		if runner.life != soldier.vitals.life {
			runner.life = soldier.vitals.life
			runner.elapsed = 0
			runner.next = 1
			runner.last_pos = soldier.body.pos
			continue
		}

		runner.elapsed += 1
		for runner.next < len(run.route.points) {
			if !run_passes(run.route.points[runner.next], runner.last_pos, soldier.body.pos, run.route.radius) {
				break
			}
			runner.next += 1
			if runner.next < len(run.route.points) do continue
			// The finish: keep the time for the HUD and the host, and put the runner
			// back at the start. Only the authority does the placing; everyone else
			// hears it as an ordinary Respawn ruling.
			runner.active = false
			runner.last_ticks = runner.elapsed
			runner.last_tick = game.world.tick
			runner.has_last = true
			run.pending[i] = Run_Finish{ticks = runner.elapsed}
			if game.authority != nil {
				// As the run scripts did, the finish kills the runner: the ordinary
				// respawn then begins the next run at the start with a zeroed timer.
				world_ask_kill(&game.world, Soldier_Id(i), false)
			}
			break
		}
		runner.last_pos = soldier.body.pos
	}
}
