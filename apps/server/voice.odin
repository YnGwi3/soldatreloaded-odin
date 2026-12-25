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
	for &other, i in sv.players {
		if !voice_allowed(sv, slot, game.Soldier_Id(i)) do continue
		server_send_message(sv, other.peer, .Voice, net.msg_voice, &m)
	}
}

// Tell a client the voice state the server holds for a slot, or that the slot is empty.
@(private = "file")
voice_status_tell :: proc(sv: ^Server, peer: net.Peer, slot: game.Soldier_Id, present: bool) {
	m := net.Msg_Voice_Status{slot = u8(slot), present = present}
	if present {
		m.mic_muted = sv.players[slot].voice_mic_muted
		m.deafened = sv.players[slot].voice_deafened
	}
	server_send_message(sv, peer, .Voice_Status, net.msg_voice_status, &m)
}

// Broadcast a player's status or slot removal to every joined client.
voice_status_broadcast :: proc(sv: ^Server, slot: game.Soldier_Id, present: bool) {
	for &player in sv.players {
		if player.joined do voice_status_tell(sv, player.peer, slot, present)
	}
}

// Give a new client the current statuses for all players already in the server.
voice_status_sync :: proc(sv: ^Server, peer: net.Peer) {
	for &player, i in sv.players {
		if player.joined do voice_status_tell(sv, peer, game.Soldier_Id(i), true)
	}
}

// A client's self-reported status: the server supplies the sender slot and relays only
// changed state. The flags describe the sender, not what other clients muted locally.
voice_status_receive :: proc(sv: ^Server, slot: game.Soldier_Id, e: ^net.Event) {
	if !sv.players[slot].joined do return
	b := net.buffer_reader(e.data[:e.size])
	kind: net.Msg_Kind
	m: net.Msg_Voice_Status
	net.msg_kind(&b, &kind)
	if kind != .Voice_Status do return
	net.msg_voice_status(&b, &m)
	if !net.buffer_done(&b) do return
	m.mic_muted = m.mic_muted || m.deafened
	player := &sv.players[slot]
	if player.voice_mic_muted == m.mic_muted && player.voice_deafened == m.deafened do return
	player.voice_mic_muted = m.mic_muted
	player.voice_deafened = m.deafened
	voice_status_broadcast(sv, slot, true)
}
