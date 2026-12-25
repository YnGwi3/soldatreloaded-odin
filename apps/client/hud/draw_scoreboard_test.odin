package hud

import "core:testing"

import sim "../../../core/game"

@(test)
voice_status_is_visible_to_teammates_only :: proc(t: ^testing.T) {
	data: Hud_Data
	data.me = 0
	data.players[0].team = .Alpha
	data.players[1].team = .Alpha
	data.players[2].team = .Bravo
	data.players[3].team = .Spectator

	testing.expect(t, voice_status_visible(&data, sim.Soldier_Id(0)), "players can see their own voice status")
	testing.expect(t, voice_status_visible(&data, sim.Soldier_Id(1)), "teammates can see each other's voice status")
	testing.expect(t, !voice_status_visible(&data, sim.Soldier_Id(2)), "opponents cannot see the status")
	testing.expect(t, !voice_status_visible(&data, sim.Soldier_Id(3)), "spectators are not teammates")

	data.players[0].team = .Spectator
	data.players[3].team = .Spectator
	testing.expect(t, !voice_status_visible(&data, sim.Soldier_Id(3)), "spectators only see their own status")
}
