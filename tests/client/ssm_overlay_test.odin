package client_test

import "core:testing"

import match "../../apps/client/match"
import net "../../core/network"

// The SSM overlay follows the local player when both waiting-room mini-games run: an
// SSM participant/queued player sees SSM, a deathmatch player or a running deathmatch
// keeps the deathmatch screen, and a player in neither sees SSM only while no
// deathmatch is being played.
@(test)
ssm_overlay_visible_follows_player_between_concurrent_minigames :: proc(t: ^testing.T) {
	me := u8(2)
	ssm: net.Msg_SSM_State
	ssm.active = true
	ssm.phase = .Waiting
	ssm.champion.slot = 0
	ssm.champion.fighter = .Ryu
	ssm.challenger.slot = net.SSM_NO_SLOT
	ssm.queue[0] = {slot = 1, fighter = .Ken}
	ssm.queue_count = 1

	gather: net.Msg_Gather_State
	gather.phase = .Idle

	testing.expect(t, match.ssm_overlay_visible(&ssm, true, &gather, true, false, me), "a bystander sees SSM while the deathmatch is idle")
	testing.expect(t, !match.ssm_overlay_visible(&ssm, true, &gather, true, true, me), "a bystander watches the running deathmatch instead")
	gather.dm_joined = true
	testing.expect(t, !match.ssm_overlay_visible(&ssm, true, &gather, true, true, me), "a deathmatch player keeps the deathmatch while SSM runs")
	testing.expect(t, !match.ssm_overlay_visible(&ssm, true, &gather, true, false, me), "and while the deathmatch waits for players")
	gather.dm_joined = false

	ssm.champion.slot = me
	testing.expect(t, match.ssm_overlay_visible(&ssm, true, &gather, true, true, me), "the SSM champion sees SSM even while the deathmatch plays")
	ssm.champion.slot = 0
	ssm.challenger.slot = me
	testing.expect(t, match.ssm_overlay_visible(&ssm, true, &gather, true, true, me), "the SSM challenger sees SSM")
	ssm.challenger.slot = net.SSM_NO_SLOT
	testing.expect(t, match.ssm_overlay_visible(&ssm, true, &gather, true, true, 1), "an SSM queued player sees SSM")
	testing.expect(t, !match.ssm_overlay_visible(&ssm, true, &gather, true, true, 4), "a spectator waits on the deathmatch screen while it plays")

	ssm.active = false
	testing.expect(t, !match.ssm_overlay_visible(&ssm, true, &gather, true, false, me), "inactive SSM never takes the screen")
	testing.expect(t, !match.ssm_overlay_visible(&ssm, false, &gather, true, false, me), "unknown SSM never takes the screen")
}

// A live fight of my own uses the Soldat crosshair, including solo practice while the
// STOP PRACTICE button stays visible; the waiting room and spectating use the pointer.
@(test)
ssm_crosshair_shown_for_live_fights_and_practice :: proc(t: ^testing.T) {
	state: net.Msg_SSM_State
	state.active = true
	state.champion.slot = 0
	state.champion.fighter = .Ryu
	state.challenger.slot = net.SSM_NO_SLOT
	state.roster_count = 1
	state.roster[0] = state.champion

	state.phase = .Waiting
	testing.expect(t, !match.ssm_crosshair_shown(&state, 0), "the waiting room shows the pointer")
	state.phase = .Fighting
	testing.expect(t, match.ssm_crosshair_shown(&state, 0), "a live match shows the crosshair")
	state.practice = true
	testing.expect(t, match.ssm_crosshair_shown(&state, 0), "practice shows the crosshair even with STOP PRACTICE visible")
	state.practice = false
	state.phase = .Countdown
	testing.expect(t, match.ssm_crosshair_shown(&state, 0), "the countdown keeps the crosshair")
	state.phase = .Round_End
	testing.expect(t, match.ssm_crosshair_shown(&state, 0), "the round end keeps the crosshair")

	state.phase = .Fighting
	state.queue[0] = {slot = 2, fighter = .Ken}
	state.queue_count = 1
	testing.expect(t, !match.ssm_crosshair_shown(&state, 2), "a queued spectator keeps the pointer")
	state.active = false
	testing.expect(t, !match.ssm_crosshair_shown(&state, 0), "an inactive game has no crosshair")
}
