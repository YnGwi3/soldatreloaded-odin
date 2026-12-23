package server

import "../../core/game"
import net "../../core/network"

// Voice relay: one 20 ms frame from a player, passed on to the other players allowed to
// hear it. The server keeps nothing: every frame is read, stamped with its sender's slot
// and sent on unreliable, then forgotten.
//
// Who hears whom (the user's channel rules):
//  - Team games: only the sender's teammates, on the same Alpha/Bravo team; the sender
//    must be on a team and spectators neither hear nor speak. A gather is a team game
//    while it is active (Vote, Playing, Between, Honour, Results). A normal public CTF
//    round is one while its round phase is Playing.
//  - Lobby / waiting room / deathmatch: every joined player but the sender, spectators
//    included. That is the gather while it is idle (its waiting room, its deathmatch and
//    SSM later) and a public server outside a CTF round (pre-round/waiting, the ended
//    round, and deathmatch mode, which has no teams).
//
// voice_team_only and voice_allowed are the whole rule; the relay and the tests use them,
// so party/SSM work needn't touch the relay.

// How long a voice frame keeps a player shown as active on the gather roster. Frames come
// every 20 ms while someone talks; this covers brief gaps between frames and words.
VOICE_ACTIVE_TICKS :: u32(30) // half a second

// Whether voice is team-only right now.
voice_team_only :: proc(sv: ^Server) -> bool {
	if sv.gather.active do return true
	if sv.gather.enabled do return false // the gather's idle phase is the lobby (deathmatch, SSM)
	if sv.settings.mode != .CTF do return false // deathmatch has no teams
	_, playing := sv.game.round.phase.(game.Playing)
	return playing
}

// Whether a voice frame from `sender` is to reach the player in `recipient`: never the
// sender itself; only joined players; and in a team game only the sender's teammates
// (so a spectator, or anyone not on Alpha/Bravo, sends to nobody and hears nobody).
voice_allowed :: proc(sv: ^Server, sender, recipient: game.Soldier_Id) -> bool {
	if sender == recipient do return false
	if !sv.players[recipient].joined do return false
	if !voice_team_only(sv) do return true
	sender_team := sv.game.world.soldiers[sender].team
	if sender_team != .Alpha && sender_team != .Bravo do return false
	return sv.game.world.soldiers[recipient].team == sender_team
}

// A .Voice frame from the player in `slot`: read it, overwrite its slot with the sender's,
// and relay it to the players voice_allowed names as an unreliable .Voice. Malformed
// frames and players who aren't joined are dropped. Nothing is retained.
voice_receive :: proc(sv: ^Server, slot: game.Soldier_Id, e: ^net.Event) {
	if !sv.players[slot].joined do return
	b := net.buffer_reader(e.data[:e.size])
	kind: net.Msg_Kind
	m: net.Msg_Voice
	net.msg_kind(&b, &kind)
	// Valid voice frames are a per-tick stream and are not flooding; malformed voice
	// frames still count, so a sprained or hostile sender is seen by the flood check.
	if kind != .Voice {
		sv.players[slot].messages += 1
		return
	}
	net.msg_voice(&b, &m)
	if !net.buffer_done(&b) {
		sv.players[slot].messages += 1
		return
	}
	// Remember who is using voice now, so the gather roster can show a mic beside them.
	if !sv.players[slot].voice_on {
		sv.players[slot].voice_on = true
		sv.gather.dirty = true
	}
	sv.players[slot].voice_last = sv.ticks
	m.slot = u8(slot) // whatever it claimed, it is who it is
	buf: [net.MTU]u8
	bytes := net.build(buf[:], .Voice, net.msg_voice, &m)
	if bytes == nil do return
	for &other, i in sv.players {
		if !voice_allowed(sv, slot, game.Soldier_Id(i)) do continue
		net.net_send(other.peer, .Voice, bytes)
	}
}
