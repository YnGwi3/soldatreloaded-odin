package network_test

// A blast the server tells of, on the client whose soldier it threw. The server measured
// it against that soldier where the thrower saw it; the client plays the soldier on ahead
// of that, by the round trips and the view's delay. Measured here against the soldier as
// it is now, one running at the thrower has passed the point the grenade went off by the
// time the word comes, and is thrown on the way it was running, at the thrower, by a
// blast that struck it in front. The wound heard with the blast carries the pose point the
// server measured it to; measured from there, the soldier is thrown as the server threw
// it, away from the thrower.

import "core:fmt"
import "core:math"
import "core:testing"

import "../../core/game"
import res "../../core/resources"

@(private = "file")
new_game :: proc() -> ^game.Game {
	g := new(game.Game)
	assert(game.game_init(g, game.DEFAULT_GAME_SETTINGS, false))
	assert(game.game_start_round(g, "ctf_Ash", seed = 7))
	return g
}

@(private = "file")
respawn :: proc(g: ^game.Game, slot: int, team: res.Team) {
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
step :: proc(g: ^game.Game, ticks: int, buttons: game.Buttons = {}) {
	for _ in 0 ..< ticks {
		commands: [game.MAX_PLAYERS]game.Command
		for i in 0 ..< 2 do commands[i] = {sequence = g.world.tick + 1, buttons = buttons, aim = g.world.soldiers[1 - i].body.pos}
		game.game_tick(g, &commands)
	}
}

// The push a told frag gives me on my client: the thrower saw me 40 to the right of
// where I am now, having run at it, on my left, since; the grenade went off on my left
// as it saw me, the thrower's side. With `wounded`, the server's word of my wound comes
// with the blast, measured to my point as it saw me.
@(private = "file")
told_frag_push :: proc(wounded: bool) -> (push, expected: [2]f32) {
	g := new_game()
	defer {game.game_destroy(g); free(g)}
	respawn(g, 0, .Alpha)
	respawn(g, 1, .Bravo)
	step(g, 90) // standing on the ground, past the spawn protection
	me := &g.world.soldiers[0]
	me.body.next_push = {}

	seen := me.body.pos + [2]f32{40, -10} // my hips, where the thrower saw me
	at := seen + [2]f32{-12, -4}
	shot := game.Shot{owner = 1, weapon = .Frag_Grenade, pos = at + [2]f32{-200, -40}, velocity = {6, 0}, number = 1}
	end := game.Shot_End{owner = 1, shot = 1, weapon = .Frag_Grenade, pos = at, blast = .Frag}
	game.world_hear(&g.world, game.Word(shot), g.world.tick)
	game.world_hear(&g.world, game.Word(end), g.world.tick)
	if wounded {
		wound := game.Damage{attacker = 1, target = 0, weapon = .Frag_Grenade, amount = 40, pos = seen, health_before = me.vitals.health}
		game.world_hear(&g.world, game.Word(game.Ruling(wound)), g.world.tick)
	}
	step(g, 1)

	// the server's push: blast_soldier's, from my point as the thrower saw me
	a := at - seen
	a = a * (1.0 / (math.sqrt(a.x * a.x + a.y * a.y) + 1.0)) * game.EXPLOSION_IMPACT_MULTIPLY
	a.y *= 2.0
	return me.body.next_push, -a
}

@(test)
told_blast_throws_as_the_server_measured_it :: proc(t: ^testing.T) {
	now, _ := told_frag_push(wounded = false)
	told, expected := told_frag_push(wounded = true)
	fmt.printfln("a frag gone off on my left as the thrower saw me: thrown %.2f,%.2f measured against me now, %.2f,%.2f from my wound's point (the server's %.2f,%.2f)", now.x, now.y, told.x, told.y, expected.x, expected.y)
	testing.expectf(t, now.x < 0, "measured against me now, the blast is behind me and throws me on, at the thrower (%.2f)", now.x)
	testing.expectf(t, abs(told.x - expected.x) < 0.001 && abs(told.y - expected.y) < 0.001, "from my wound's point, I am thrown as the server threw me: %v, not %v", expected, told)
	testing.expectf(t, told.x > 0, "away from the thrower (%.2f)", told.x)
}
