package server

import "core:testing"

import "../../core/game"
import res "../../core/resources"

// All twenty official routes load, and each belongs to its map and mode.
@(test)
run_routes_load_for_the_ten_default_maps :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	for name in RUN_DEFAULT_MAPS {
		for mode in ([2]string{"run", "rope"}) {
			route, ok := res.run_route_load("data", name, mode)
			testing.expectf(t, ok, "%s %s route loads", name, mode)
			if !ok do continue
			testing.expect_value(t, route.map_name, name)
			testing.expect_value(t, route.mode, mode)
			testing.expect(t, len(route.points) >= 2, "a route has a start and a finish")
			testing.expect(t, route.revision >= 1, "a route has a revision")
			res.run_route_destroy(&route)
		}
	}
}

// A run starts on the route's first point, passes its checkpoints in order, records the
// elapsed time, and puts the runner at the start for the next run. The same world and
// spawn rules make Rope Run force the rope and keep the map clear of weapons and kits.
@(test)
run_course_timing_and_rope_rules :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	settings := game.DEFAULT_GAME_SETTINGS
	settings.mode = .Run
	g := new(game.Game)
	defer {
		game.game_destroy(g)
		free(g)
	}
	testing.expect(t, game.game_init(g, settings, authority = true))
	testing.expect(t, game.game_start_round(g, "ctf_Guardian", seed = 7))
	route, route_ok := res.run_route_load("data", "ctf_Guardian", "run")
	testing.expect(t, route_ok)
	testing.expect(t, g.world.rules.run)
	testing.expect(t, g.world.rules.run_start_set)
	testing.expect(t, !g.world.rules.flags && !g.world.rules.pickups)
	testing.expect_value(t, g.world.rules.max_grenades, i32(0))
	for thing in g.world.things {
		testing.expect_value(t, thing.kind, game.Thing_Kind.None)
	}

	game.soldier_place(g, 0, .Alpha, remote = false)
	testing.expect_value(t, g.world.soldiers[0].body.pos, route.points[0])

	game.run_update(g) // the first tick starts the run
	runner := &g.run.runners[0]
	testing.expect(t, runner.active)
	testing.expect_value(t, runner.elapsed, i32(0))
	testing.expect_value(t, runner.next, 1)

	for point, i in route.points[1:] {
		g.world.soldiers[0].body.pos = point
		game.run_update(g)
		if i < len(route.points) - 2 {
			testing.expect_value(t, runner.next, i + 2)
			continue
		}
		finish, finished := game.run_take_finish(&g.run, 0)
		testing.expect(t, finished, "the finish is reported once")
		testing.expect_value(t, finish.ticks, i32(len(route.points) - 1))
		testing.expect_value(t, runner.last_ticks, finish.ticks)
		testing.expect(t, runner.has_last)
		testing.expect(t, !runner.active)
	}

	// The finish kills the runner; the ordinary respawn begins a fresh run at the start.
	commands: [game.MAX_PLAYERS]game.Command
	for _ in 0 ..< 10 {
		game.game_tick(g, &commands)
		if runner.active do break
	}
	testing.expect(t, runner.active)
	testing.expect_value(t, runner.elapsed, i32(0))
	testing.expect_value(t, runner.next, 1)
	testing.expect_value(t, g.world.soldiers[0].body.pos, route.points[0])

	// A respawn that didn't go through death, as falling out of bounds causes, is a
	// fresh life at the start: the timer and checkpoint progress begin again.
	g.world.soldiers[0].body.pos = route.points[1]
	game.run_update(g)
	testing.expect_value(t, runner.elapsed, i32(1))
	testing.expect_value(t, runner.next, 2)
	game.soldier_place(g, 0, .Alpha, remote = false)
	game.run_update(g)
	testing.expect(t, runner.active)
	testing.expect_value(t, runner.elapsed, i32(0))
	testing.expect_value(t, runner.next, 1)
	testing.expect_value(t, g.world.soldiers[0].body.pos, route.points[0])

	// The client sends the self-kill button for a reload press in a run; the resulting
	// death and respawn likewise clear the run's time.
	g.world.soldiers[0].body.pos = route.points[1]
	game.run_update(g)
	testing.expect_value(t, runner.elapsed, i32(1))
	retry: [game.MAX_PLAYERS]game.Command
	retry[0].buttons = {.Suicide}
	game.game_tick(g, &retry)
	for _ in 0 ..< 10 {
		if runner.active do break
		game.game_tick(g, &commands)
	}
	testing.expect(t, runner.active)
	testing.expect_value(t, runner.elapsed, i32(0))
	testing.expect_value(t, runner.next, 1)
	testing.expect_value(t, g.world.soldiers[0].body.pos, route.points[0])
	res.run_route_destroy(&route)

	// Rope Run keeps the ordinary world and only swaps the rules: rope gear, no guns,
	// no flags, no kits.
	settings.mode = .Rope_Run
	rope := new(game.Game)
	defer {
		game.game_destroy(rope)
		free(rope)
	}
	testing.expect(t, game.game_init(rope, settings, authority = true))
	testing.expect(t, game.game_start_round(rope, "ctf_Guardian", seed = 7))
	game.soldier_place(rope, 0, .Alpha, remote = false)
	soldier := &rope.world.soldiers[0]
	testing.expect_value(t, soldier.gear, res.Gear.Rope)
	testing.expect_value(t, soldier.loadout.primary, res.Weapon.Punch)
	testing.expect_value(t, soldier.loadout.secondary, res.Weapon.Punch)
	testing.expect(t, rope.world.rules.force_rope)
	testing.expect(t, rope.world.rules.run_rope)
	testing.expect(t, rope.world.rules.rope)
}
