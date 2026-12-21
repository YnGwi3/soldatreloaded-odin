package client_test

import "core:testing"

import "../../apps/client/match"
import "../../apps/client/online"
import "../../core/game"
import network "../../core/network"
import res "../../core/resources"

// Joined while the game is paused, and placed: the weapons menu comes up for my first
// life, as it does while the round is played, and not only once the game goes on (it
// never did, and I went on with my fists). Once the round is over it waits for the next.
@(test)
weapons_menu_while_paused :: proc(t: ^testing.T) {
	g := new(game.Game)
	defer free(g)
	testing.expect(t, game.game_init(g, game.DEFAULT_GAME_SETTINGS, authority = true))
	defer game.game_destroy(g)
	testing.expect(t, game.game_start_round(g, "ctf_Ash", seed = 1))
	g.world.soldiers[0].loadout = {.Punch, .Knife, .Jets}
	game.soldier_place(g, 0, .Alpha, remote = false)
	config := res.DEFAULT_CLIENT_CONFIG
	m := new(match.Match)
	defer free(m)
	m.mode = .Online
	m.game = g
	m.config = &config
	m.limbo.team_asked = true

	g.round.phase = game.Ended{countdown = game.ROUND_END_TICKS}
	match.limbo_tick(m)
	testing.expect(t, .Weapons not_in m.hud.menus.open, "not over the round's scores")

	g.round.phase = game.Paused{}
	match.limbo_tick(m)
	testing.expect(t, .Weapons in m.hud.menus.open, "up while paused, for my first life")
}

// Offline, watching till I pick a team: the team menu comes up, not the weapons. Placed
// on alpha, the weapons menu comes up for that first life; switched to bravo alive, it
// comes up again, the new team's first life (it didn't, and bravo went on unarmed).
@(test)
weapons_menu_on_team_change :: proc(t: ^testing.T) {
	g := new(game.Game)
	defer free(g)
	testing.expect(t, game.game_init(g, game.DEFAULT_GAME_SETTINGS, authority = true))
	defer game.game_destroy(g)
	testing.expect(t, game.game_start_round(g, "ctf_Ash", seed = 1))
	g.world.soldiers[0].loadout = {.Punch, .Knife, .Jets}
	game.soldier_place(g, 0, .Spectator, remote = false)
	config := res.DEFAULT_CLIENT_CONFIG
	m := new(match.Match)
	defer free(m)
	m.mode = .Offline
	m.game = g
	m.config = &config

	match.limbo_tick(m)
	testing.expect(t, .Team in m.hud.menus.open, "the team asked, watching at the start")
	testing.expect(t, .Weapons not_in m.hud.menus.open, "no weapons while watching")

	game.soldier_place(g, 0, .Alpha, remote = false)
	match.limbo_tick(m)
	testing.expect(t, .Weapons in m.hud.menus.open, "up for the first life on alpha")

	m.hud.menus.open -= {.Weapons} // a primary picked
	match.limbo_tick(m)
	game.soldier_place(g, 0, .Bravo, remote = false)
	match.limbo_tick(m)
	testing.expect(t, .Weapons in m.hud.menus.open, "up again for the first life on bravo")
}

// During the gather map-start hold a live soldier can close the weapons menu and open
// it again to pick another primary; choosing a weapon must not lock the menu shut.
@(test)
weapons_menu_reopens_after_pick_during_map_start_hold :: proc(t: ^testing.T) {
	g := new(game.Game)
	defer free(g)
	testing.expect(t, game.game_init(g, game.DEFAULT_GAME_SETTINGS, authority = true))
	defer game.game_destroy(g)
	testing.expect(t, game.game_start_round(g, "ctf_Ash", seed = 1))
	g.world.soldiers[0].loadout = {.Punch, .Knife, .Jets}
	game.soldier_place(g, 0, .Alpha, remote = false)
	config := res.DEFAULT_CLIENT_CONFIG
	line := new(online.Line)
	defer free(line)
	line.paused = true
	line.pause_by_slot = network.PAUSE_MAP_START
	m := new(match.Match)
	defer free(m)
	m.mode = .Online
	m.game = g
	m.config = &config
	m.line = line

	match.weapons_menu_key(m)
	testing.expect(t, .Weapons in m.hud.menus.open, "the weapons menu opens during the hold")
	m.hud.menus.open -= {.Weapons} // a primary was chosen and the menu closed
	match.weapons_menu_key(m)
	testing.expect(t, .Weapons in m.hud.menus.open, "the weapons menu reopens to pick another primary")
	match.weapons_menu_key(m)
	testing.expect(t, .Weapons not_in m.hud.menus.open, "the key closes it again")
	match.weapons_menu_key(m)
	testing.expect(t, .Weapons in m.hud.menus.open, "and opens it once more")
}
