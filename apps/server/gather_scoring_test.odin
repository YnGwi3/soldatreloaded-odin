package server

import sa "core:container/small_array"
import "core:testing"

import "../../core/game"
import res "../../core/resources"
import "../../core/utils"

@(private = "file")
scoring_clear_output :: proc(sv: ^Server) {
	sa.clear(&sv.game.output.events)
	sa.clear(&sv.game.output.rulings)
}

// The soldat-stats-web score inputs: clean captures, flag-carry time, kills of the enemy
// carrier, covering kills credited only on a capture, and the returns' cap-equivalent
// value.
@(test)
gather_scoring_stats :: proc(t: ^testing.T) {
	sv := new(Server)
	defer free(sv)
	sv.game = new(game.Game)
	defer free(sv.game)
	g := &sv.gather
	g.enabled, g.active = true, true
	g.phase = .Playing
	g.match_id = 1
	g.maps_played = 1
	g.roster_count = 6
	for i in 0 ..< 6 {
		slot := game.Soldier_Id(i)
		g.roster[i] = slot
		player := &sv.players[slot]
		player.joined = true
		player.gather_in_match = true
		player.account_id = i64(i + 1)
		player.team = .Alpha if i < 3 else .Bravo
		g.series_accounts[slot] = player.account_id
	}
	for i in 0 ..< game.MAX_THINGS {
		g.flag_clean_valid[i] = true
		g.flag_clean_owner[i] = nil
	}
	g.flag_drop_tick = {}
	g.cover_pending = {}
	sv.game.round.phase = game.Playing{}
	sv.game.world.things[0] = {kind = .Alpha_Flag}
	sv.game.world.things[1] = {kind = .Bravo_Flag}

	// Carry time counts each running tick the enemy flag is in a player's hands.
	sv.game.world.things[1].holder = game.Soldier_Id(0)
	gather_observe_tick(sv)
	testing.expect_value(t, g.stats[0].flag_carry_ticks, i64(1))
	testing.expect_value(t, g.stats[1].flag_carry_ticks, i64(0))

	// A capture from the first grab at home is clean.
	scoring_clear_output(sv)
	sa.push_back(&sv.game.output.rulings, game.Flag_Grab{soldier = game.Soldier_Id(0), flag = 1})
	sa.push_back(&sv.game.output.rulings, game.Flag_Capture{soldier = game.Soldier_Id(0), flag = 1})
	gather_observe_tick(sv)
	testing.expect_value(t, g.stats[0].clean_caps, i64(1))

	// Throwing the flag voids the clean run: a later grab and cap is not clean.
	scoring_clear_output(sv)
	sa.push_back(&sv.game.output.rulings, game.Flag_Grab{soldier = game.Soldier_Id(0), flag = 1})
	sa.push_back(&sv.game.output.rulings, game.Flag_Throw{soldier = game.Soldier_Id(0), flag = 1})
	sa.push_back(&sv.game.output.rulings, game.Flag_Grab{soldier = game.Soldier_Id(0), flag = 1})
	sa.push_back(&sv.game.output.rulings, game.Flag_Capture{soldier = game.Soldier_Id(0), flag = 1})
	gather_observe_tick(sv)
	testing.expect_value(t, g.stats[0].clean_caps, i64(1))

	// A dropped flag this tick plus a kill of that soldier counts as a carrier kill.
	scoring_clear_output(sv)
	sv.game.world.things[1].holder = nil
	sa.push_back(&sv.game.output.events, game.Flag_Drop{soldier = game.Soldier_Id(3), flag = 1})
	sa.push_back(&sv.game.output.rulings, game.Kill{killer = game.Soldier_Id(0), target = game.Soldier_Id(3)})
	gather_observe_tick(sv)
	testing.expect_value(t, g.stats[0].carrier_kills, i64(1))

	// A kill by another teammate while one carries the enemy flag is a covering kill,
	// credited only when the run ends in a capture.
	scoring_clear_output(sv)
	sv.game.world.things[1].holder = game.Soldier_Id(1)
	sa.push_back(&sv.game.output.rulings, game.Kill{killer = game.Soldier_Id(0), target = game.Soldier_Id(3)})
	sa.push_back(&sv.game.output.rulings, game.Flag_Capture{soldier = game.Soldier_Id(1), flag = 1})
	gather_observe_tick(sv)
	testing.expect_value(t, g.stats[0].covering_kills, i64(1))

	// A return's value is how far the flag came home, clamped to 0..1.
	polymap := new(res.Poly_Map)
	spawns := make([]res.Spawnpoint, 2)
	spawns[0] = {active = true, pos = {0, 0}, kind = .Alpha_Flag}
	spawns[1] = {active = true, pos = {100, 0}, kind = .Bravo_Flag}
	polymap.spawnpoints = spawns
	sv.game.world.polymap = polymap
	defer {
		sv.game.world.polymap = nil
		delete(spawns)
		free(polymap)
	}
	scoring_clear_output(sv)
	sa.push_back(&sv.game.output.rulings, game.Flag_Return{flag = 0, returner = game.Soldier_Id(0), pos = {25, 0}})
	gather_observe_tick(sv)
	testing.expectf(t, utils.length({f32(g.stats[0].return_value - 0.25), 0}) < 0.001, "return value %v", g.stats[0].return_value)
}

@(test)
gather_mvp_uses_best_average_score :: proc(t: ^testing.T) {
	g: Gather
	g.roster_count = 6
	for i in 0 ..< 6 {
		g.roster[i] = game.Soldier_Id(i)
		g.series_accounts[i] = i64(i + 1)
		g.series_stats[i] = {kills = 1}
	}
	g.rating_ready = true
	g.series_rating[0] = 8.0
	g.series_rating[1] = 7.0
	// More kills does not beat a better average round score.
	g.series_stats[1].kills = 100
	testing.expect_value(t, gather_mvp_slot(&g), u8(0))
	// The other direction: the higher average wins.
	g.series_rating[2] = 9.0
	testing.expect_value(t, gather_mvp_slot(&g), u8(2))
}
