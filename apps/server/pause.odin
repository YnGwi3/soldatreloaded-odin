package server

import "core:fmt"
import "core:strings"

import "../../core/game"
import net "../../core/network"
import "../../core/utils"

// Pausing a round, by a player or an admin.
//
// A player says "!p" to pause a round that is being played and "!up" to resume it. Only the
// player who paused may unpause, and each player may pause once per round (or map: the
// count is reset when a new round starts). Spectators and bots can't pause, and the round
// has to be Playing: an ended round or the waiting room's own pause can't be paused again.
// An admin's /pause and /unpause (or a script's server.pause()) always own the pause: an
// admin pause overrides a player's, and an admin unpause clears the player owner.
//
// Every pause or unpause is sent to every joined player as Msg_Pause, and a player who
// joins while the round stands is sent the current state after its Map and Welcome.
//
// The waiting-room deathmatch pauses itself while fewer than two players are opted in.
// That pause is marked here too (pause_dm) so its own count check only ever resumes a
// pause it made, never a player's !p or an admin's pause.

// Whether a player may start a pause now: joined, not a bot, and on a team (or in the
// waiting-room deathmatch) rather than spectating.
@(private = "file")
pause_player_can_pause :: proc(sv: ^Server, slot: game.Soldier_Id) -> bool {
	if int(slot) >= MAX_PLAYERS do return false
	player := &sv.players[slot]
	if !player.joined || player.bot do return false
	if !player.chose_team || player.team == .Spectator do return false
	return sv.game.world.soldiers[slot].team != .Spectator
}

// "!p" / "!pause": pause the round. Tells the player why when it can't.
@(private = "file")
pause_player_pause :: proc(sv: ^Server, slot: game.Soldier_Id) {
	round := &sv.game.round
	// Spectators and bots never pause, whatever the round is doing.
	if !pause_player_can_pause(sv, slot) {
		tell(sv, slot, "Spectators can't pause the game.")
		return
	}
	if _, playing := round.phase.(game.Playing); !playing {
		if server_paused(sv) {
			if owner, has := sv.pause_owner.?; has && pause_player_can_pause(sv, owner) {
				tell(sv, slot, fmt.tprintf("The game is already paused by %s. Only %s can unpause it with !up.", utils.short_string_text(&sv.players[owner].name), utils.short_string_text(&sv.players[owner].name)))
			} else {
				tell(sv, slot, "The game is already paused.")
			}
		} else {
			tell(sv, slot, "The game isn't being played.")
		}
		return
	}
	if sv.pause_used[slot] {
		tell(sv, slot, "You have already paused this round. Each player may pause once per round.")
		return
	}
	if !game.round_pause(round, true) {
		tell(sv, slot, "The game isn't being played.")
		return
	}
	player := &sv.players[slot]
	name := utils.short_string_text(&player.name)
	sv.pause_owner = slot
	sv.pause_dm = false
	sv.pause_used[slot] = true
	pause_broadcast(sv, true, u8(slot), player.name)
	server_say_kind(sv, .Game, {}, fmt.tprintf("Game paused by %s. Only %s can unpause with !up (one pause per player per round).", name, name))
}

// "!up" / "!unpause": resume the round, if this player paused it.
@(private = "file")
pause_player_unpause :: proc(sv: ^Server, slot: game.Soldier_Id) {
	if !server_paused(sv) {
		tell(sv, slot, "The game isn't paused.")
		return
	}
	owner, has := sv.pause_owner.?
	if !has || int(owner) != int(slot) {
		if has && pause_player_can_pause(sv, owner) {
			name := utils.short_string_text(&sv.players[owner].name)
			tell(sv, slot, fmt.tprintf("Only %s can unpause this game. %s paused it with !p.", name, name))
		} else if sv.pause_dm {
			tell(sv, slot, "The game is paused for the deathmatch waiting room, not by a player.")
		} else {
			tell(sv, slot, "An admin paused the game; only an admin can unpause it.")
		}
		return
	}
	if !game.round_pause(&sv.game.round, false) {
		tell(sv, slot, "The game isn't paused.")
		return
	}
	player := &sv.players[slot]
	sv.pause_owner = nil
	sv.pause_dm = false
	pause_broadcast(sv, false, u8(slot), player.name)
	server_say_kind(sv, .Game, {}, fmt.tprintf("Game unpaused by %s.", utils.short_string_text(&player.name)))
}

// A player's chat line starting with "!" (without the "!"): !p / !pause and !up / !unpause
// are the pause commands, any other "!" line is left to the chat and scripts. True if the
// line was a pause command and was handled.
pause_command :: proc(sv: ^Server, slot: game.Soldier_Id, text: string) -> bool {
	if int(slot) >= MAX_PLAYERS do return false
	word, _ := next_word(text)
	lower := strings.to_lower(word, context.temp_allocator)
	switch lower {
	case "p", "pause":
		pause_player_pause(sv, slot)
		return true
	case "up", "unpause":
		pause_player_unpause(sv, slot)
		return true
	}
	return false
}

// The current pause state as Msg_Pause: paused, and the player who owns it (or
// PAUSE_NO_PLAYER for an admin or waiting-room pause).
pause_current_message :: proc(sv: ^Server) -> net.Msg_Pause {
	m := net.Msg_Pause{paused = server_paused(sv), by_slot = net.PAUSE_NO_PLAYER}
	if owner, has := sv.pause_owner.?; has && int(owner) < MAX_PLAYERS && sv.players[owner].joined {
		m.by_slot = u8(owner)
		m.by_name = sv.players[owner].name
	}
	return m
}

// Tell one peer the current pause state. Sent after the peer's Map so the client doesn't
// clear it as part of starting the map.
pause_tell :: proc(sv: ^Server, peer: net.Peer) {
	m := pause_current_message(sv)
	net.net_send_message(peer, .Pause, net.msg_pause, &m)
}

// Tell every joined player that the game was paused or unpaused, and by whom: a player's
// slot and name, or PAUSE_NO_PLAYER and no name for an admin's or the server's.
pause_broadcast :: proc(sv: ^Server, paused: bool, by_slot: u8, by_name: net.Name) {
	m := net.Msg_Pause{paused = paused, by_slot = by_slot, by_name = by_name}
	broadcast(sv, .Pause, net.msg_pause, &m)
}

// A new round or map: no pause owner, no waiting-room hold, and everyone's one pause back.
pause_round_reset :: proc(sv: ^Server) {
	sv.pause_owner = nil
	sv.pause_dm = false
	sv.pause_used = {}
}

// The waiting-room deathmatch's own pause while fewer than two players are opted in. It
// never touches a player's or an admin's pause, and only resumes a pause it made itself.
// True if it changed the round's phase.
pause_dm_set :: proc(sv: ^Server, paused: bool) -> bool {
	round := &sv.game.round
	if paused {
		if server_paused(sv) do return false
		if !game.round_pause(round, true) do return false
		sv.pause_dm = true
		return true
	}
	if !sv.pause_dm do return false
	if !game.round_pause(round, false) do return false
	sv.pause_dm = false
	return true
}

// The pauser left: resume the game and tell everyone. Also clears the leaving slot's
// once-per-round pause for whoever takes it next.
pause_player_left :: proc(sv: ^Server, slot: game.Soldier_Id) {
	if int(slot) < MAX_PLAYERS do sv.pause_used[slot] = false
	owner, has := sv.pause_owner.?
	if !has || int(owner) != int(slot) do return
	sv.pause_owner = nil
	if !server_paused(sv) do return
	if game.round_pause(&sv.game.round, false) {
		sv.pause_dm = false
		pause_broadcast(sv, false, net.PAUSE_NO_PLAYER, {})
		server_say_kind(sv, .Game, {}, fmt.tprintf("Game unpaused: %s left.", utils.short_string_text(&sv.players[slot].name)))
	}
}
