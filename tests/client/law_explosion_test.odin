package client_test

import "core:container/small_array"
import "core:testing"

import sim "../../core/game"

// A LAW rocket that flies into the map goes off there, instead of ricocheting away and
// disappearing; its blast is an Explosion event at the impact and the bullet ends.
@(test)
law_rocket_explodes_on_map_impact :: proc(t: ^testing.T) {
	g := new(sim.Game); defer free(g)
	testing.expect(t, sim.game_init(g, sim.DEFAULT_GAME_SETTINGS, authority = true))
	defer sim.game_destroy(g)
	testing.expect(t, sim.game_start_round(g, "ctf_Ash", seed = 1))
	sim.soldier_place(g, 0, .Alpha, remote = false)
	commands: [sim.MAX_PLAYERS]sim.Command
	for _ in 0 ..< 30 do sim.game_tick(g, &commands)

	s := &g.world.soldiers[0]
	// Straight down into the floor from just above the soldier's feet.
	id, fired := sim.bullet_fire(&g.world, &g.resources, sim.Shot{
		owner = 0, weapon = .LAW, pos = s.body.pos + {0, -30}, velocity = {0, 60},
		damage = g.resources.weapons[.LAW].stats.damage, number = 1,
	})
	testing.expect(t, fired, "the LAW regression rocket is in flight")
	exploded := false
	for _ in 0 ..< 120 {
		sim.game_tick(g, &commands)
		for event in small_array.slice(&g.output.events) {
			#partial switch e in event {
			case sim.Explosion:
				if e.weapon == .M79 do exploded = true
			}
		}
		if exploded do break
	}
	testing.expect(t, exploded, "the LAW rocket explodes when it meets the map")
	testing.expect(t, !g.world.bullets[id].active, "the LAW rocket ends after its map-impact explosion")

}
