package client_test

import "core:testing"

import match "../../apps/client/match"
import net "../../core/network"

// The SSF3 overlay follows the local player when both waiting-room mini-games run: an
// SSF3 participant/queued player sees SSF3, a deathmatch player or a running deathmatch
// keeps the deathmatch screen, and a player in neither sees SSF3 only while no
// deathmatch is being played.
@(test)
ssf3_overlay_visible_follows_player_between_concurrent_minigames :: proc(t: ^testing.T) {
	me := u8(2)
	ssf3: net.Msg_SSF3_State
	ssf3.active = true
	ssf3.phase = .Waiting
	ssf3.champion.slot = 0
	ssf3.champion.fighter = .Ryu
	ssf3.challenger.slot = net.SSF3_NO_SLOT
	ssf3.queue[0] = {slot = 1, fighter = .Ken}
	ssf3.queue_count = 1

	gather: net.Msg_Gather_State
	gather.phase = .Idle

	testing.expect(t, match.ssf3_overlay_visible(&ssf3, true, &gather, true, false, me), "a bystander sees SSF3 while the deathmatch is idle")
	testing.expect(t, !match.ssf3_overlay_visible(&ssf3, true, &gather, true, true, me), "a bystander watches the running deathmatch instead")
	gather.dm_joined = true
	testing.expect(t, !match.ssf3_overlay_visible(&ssf3, true, &gather, true, true, me), "a deathmatch player keeps the deathmatch while SSF3 runs")
	testing.expect(t, !match.ssf3_overlay_visible(&ssf3, true, &gather, true, false, me), "and while the deathmatch waits for players")
	gather.dm_joined = false

	ssf3.champion.slot = me
	testing.expect(t, match.ssf3_overlay_visible(&ssf3, true, &gather, true, true, me), "the SSF3 champion sees SSF3 even while the deathmatch plays")
	ssf3.champion.slot = 0
	ssf3.challenger.slot = me
	testing.expect(t, match.ssf3_overlay_visible(&ssf3, true, &gather, true, true, me), "the SSF3 challenger sees SSF3")
	ssf3.challenger.slot = net.SSF3_NO_SLOT
	testing.expect(t, match.ssf3_overlay_visible(&ssf3, true, &gather, true, true, 1), "an SSF3 queued player sees SSF3")
	testing.expect(t, !match.ssf3_overlay_visible(&ssf3, true, &gather, true, true, 4), "a spectator waits on the deathmatch screen while it plays")

	ssf3.active = false
	testing.expect(t, !match.ssf3_overlay_visible(&ssf3, true, &gather, true, false, me), "inactive SSF3 never takes the screen")
	testing.expect(t, !match.ssf3_overlay_visible(&ssf3, false, &gather, true, false, me), "unknown SSF3 never takes the screen")
}

// A live fight of my own uses the Soldat crosshair, including solo practice while the
// STOP PRACTICE button stays visible; the waiting room and spectating use the pointer.
@(test)
ssf3_crosshair_shown_for_live_fights_and_practice :: proc(t: ^testing.T) {
	state: net.Msg_SSF3_State
	state.active = true
	state.champion.slot = 0
	state.champion.fighter = .Ryu
	state.challenger.slot = net.SSF3_NO_SLOT
	state.roster_count = 1
	state.roster[0] = state.champion

	state.phase = .Waiting
	testing.expect(t, !match.ssf3_crosshair_shown(&state, 0), "the waiting room shows the pointer")
	state.phase = .Fighting
	testing.expect(t, match.ssf3_crosshair_shown(&state, 0), "a live match shows the crosshair")
	state.practice = true
	testing.expect(t, match.ssf3_crosshair_shown(&state, 0), "practice shows the crosshair even with STOP PRACTICE visible")
	state.practice = false
	state.phase = .Countdown
	testing.expect(t, match.ssf3_crosshair_shown(&state, 0), "the countdown keeps the crosshair")
	state.phase = .Round_End
	testing.expect(t, match.ssf3_crosshair_shown(&state, 0), "the round end keeps the crosshair")

	state.phase = .Fighting
	state.queue[0] = {slot = 2, fighter = .Ken}
	state.queue_count = 1
	testing.expect(t, !match.ssf3_crosshair_shown(&state, 2), "a queued spectator keeps the pointer")
	state.active = false
	testing.expect(t, !match.ssf3_crosshair_shown(&state, 0), "an inactive game has no crosshair")
}
