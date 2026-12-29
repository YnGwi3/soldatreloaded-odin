package online

import "../../../core/network"
import "../../../core/utils"

// The gather queue's limbo, as the client's screens see it: the player is queued
// for the public gather, the queue is still filling (the gather is idle), and the player
// is in neither waiting-room mini-game. A limbo player chooses what to do while waiting
// (the widget, the deathmatch or Super Soldat Mates) or stays in the client hub; when six
// players are ready the acceptance window pulls the game window back up.
//
// The helpers here are shared by the menu (the hub's limbo popup), the match (the
// in-game popup) and main (the widget's auto-restore and the hub's match switch).
//
//   party.odin   the queue and party rules      ssm.odin   the Super Soldat Mates rules

// The mini-games a queued player can join from the limbo popup. Add a game here and in
// the limbo popup's table (queue/limbo.odin) to offer another one.
Mini_Game :: enum {
	None,
	Deathmatch,
	Run,
	Rope,
	Ssm,
}

// The player is queued, the gather is idle, and they are in neither mini-game: the limbo
// state the popup offers its choices from.
line_gather_limbo :: proc(n: ^Line) -> bool {
	if n == nil || !line_live(n) || !n.gather_known do return false
	state := &n.gather
	if state.phase != .Idle do return false
	pui := gather_party_ui(state, &n.gather_party, n.gather_party_known, u8(n.slot), n.hello.token.length > 0)
	if !pui.queued do return false
	if state.dm_joined do return false
	if role, _ := ssm_role_of(&n.ssm, u8(n.slot)); role != .None do return false
	return true
}

// Six are queued and the twenty-second acceptance window is open (public queue, friend
// party or clan challenge): the game restores to show ACCEPT (the hub switches to the
// match, the widget comes back as the game).
line_gather_accepting :: proc(n: ^Line) -> bool {
	if n == nil || !line_live(n) || !n.gather_known do return false
	state := &n.gather
	if state.phase != .Accept do return false
	pui := gather_party_ui(state, &n.gather_party, n.gather_party_known, u8(n.slot), n.hello.token.length > 0)
	return pui.queued
}

// Whether a client waiting in the hub must now open the match on its live line: the
// gather has started for this player (the acceptance window, or a reconnection into a
// running gather), while an ordinary idle queue waits in the hub.
line_gather_enter_now :: proc(n: ^Line) -> bool {
	if n == nil || !line_live(n) || !n.gather_known do return false
	if n.gather.my_team != .None do return true
	pui := gather_party_ui(&n.gather, &n.gather_party, n.gather_party_known, u8(n.slot), n.hello.token.length > 0)
	return pui.queued && n.gather.phase != .Idle
}

// Whether `slot` is in a waiting-room mini-game: the deathmatch or Super Soldat Mates.
line_in_mini_game :: proc(n: ^Line, slot: u8) -> bool {
	if n == nil || !line_live(n) || !n.gather_known do return false
	if n.gather.dm_joined do return true
	role, _ := ssm_role_of(&n.ssm, slot)
	return role != .None
}

// A gather match worker, not the public lobby: only workers send their map pool, and a
// player reconnected into a running gather there has a team already (so is not merely a
// worker address to skip when looking for the lobby).
line_is_gather_worker :: proc(n: ^Line) -> bool {
	return n != nil && n.gather_known && n.gather_pool_known && n.gather.my_team == .None
}

// The queue's names, oldest slot first, for the limbo popup and the widget.
gather_queue_names :: proc(state: ^network.Msg_Gather_State, names: ^[network.GATHER_ROSTER_MAX]string) -> int {
	count := 0
	for i in 0 ..< min(int(state.queue_count), network.GATHER_ROSTER_MAX) {
		name := utils.short_string_text(&state.queue_names[i])
		if name == "" do continue
		names[count] = name
		count += 1
	}
	return count
}
