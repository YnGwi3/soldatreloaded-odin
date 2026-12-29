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
//
// A player's !p pause auto-resumes after PAUSE_PLAYER_LIMIT_SECONDS (45 s); an admin's
// pause and the waiting-room DM pause have no time limit. A gather map's 10 s ready-up
// hold (PAUSE_MAP_START, gather.map_start_hold) is separate: !p is refused during it,
// the 45 s player timer never owns it, and only the gather timer or an admin can end it.

PAUSE_PLAYER_LIMIT_SECONDS :: 45
PAUSE_PLAYER_LIMIT_TICKS :: 45 * game.TICK_RATE
PAUSE_RESUME_SECONDS :: 4
PAUSE_RESUME_TICKS :: 4 * game.TICK_RATE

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
	if sv.gather.enabled && sv.gather.map_start_hold {
		tell(sv, slot, "The game is paused for the map start countdown.")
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
	sv.pause_deadline = sv.ticks + u32(PAUSE_PLAYER_LIMIT_TICKS)
	sv.pause_resume_deadline = 0
	sv.pause_resume_sent = 0
	pause_broadcast(sv, true, u8(slot), player.name)
	server_say_kind(sv, .Game, {}, fmt.tprintf("Game paused by %s. Only %s can unpause with !up (auto-unpauses after %d seconds; one pause per player per round).", name, name, PAUSE_PLAYER_LIMIT_SECONDS))
}

// "!up" / "!unpause": resume the round, if this player paused it.
@(private = "file")
pause_player_unpause :: proc(sv: ^Server, slot: game.Soldier_Id) {
	if !server_paused(sv) {
		tell(sv, slot, "The game isn't paused.")
		return
	}
	if sv.gather.enabled && sv.gather.map_start_hold {
		tell(sv, slot, "The game is paused for the map start countdown.")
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
	player := &sv.players[slot]
	if sv.pause_resume_deadline != 0 {
		tell(sv, slot, "The game is already resuming.")
		return
	}
	sv.pause_deadline = 0 // the resume countdown owns the pause now
	sv.pause_resume_deadline = sv.ticks + u32(PAUSE_RESUME_TICKS)
	sv.pause_resume_sent = PAUSE_RESUME_SECONDS
	pause_broadcast(sv, true, u8(slot), player.name, PAUSE_RESUME_SECONDS)
	server_say_kind(sv, .Game, {}, fmt.tprintf("Game unpausing in %d seconds.", PAUSE_RESUME_SECONDS))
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
	if sv.gather.enabled && sv.gather.map_start_hold {
		m.by_slot = net.PAUSE_MAP_START
		return m
	}
	if owner, has := sv.pause_owner.?; has && int(owner) < MAX_PLAYERS && sv.players[owner].joined {
		m.by_slot = u8(owner)
		m.by_name = sv.players[owner].name
	}
	if m.paused && sv.pause_resume_deadline != 0 && i64(sv.ticks) < i64(sv.pause_resume_deadline) {
		remaining := (sv.pause_resume_deadline - sv.ticks + game.TICK_RATE - 1) / game.TICK_RATE
		m.resume_seconds = u8(clamp(remaining, 1, 255))
	}
	if m.paused && sv.pause_deadline != 0 && i64(sv.ticks) < i64(sv.pause_deadline) {
		remaining := (sv.pause_deadline - sv.ticks + game.TICK_RATE - 1) / game.TICK_RATE
		if remaining <= 5 do m.auto_resume_seconds = u8(clamp(remaining, 1, 255))
	}
	return m
}

// Tell one peer the current pause state. Sent after the peer's Map so the client doesn't
// clear it as part of starting the map.
pause_tell :: proc(sv: ^Server, peer: net.Peer) {
	m := pause_current_message(sv)
	server_send_message(sv, peer, .Pause, net.msg_pause, &m)
}

// Tell every joined player that the game was paused or unpaused, and by whom: a player's
// slot and name, or PAUSE_NO_PLAYER and no name for an admin's or the server's.
pause_broadcast :: proc(sv: ^Server, paused: bool, by_slot: u8, by_name: net.Name, resume_seconds: u8 = 0) {
	m := net.Msg_Pause{paused = paused, by_slot = by_slot, by_name = by_name, resume_seconds = resume_seconds}
	broadcast(sv, .Pause, net.msg_pause, &m)
}

@(private = "file")
pause_broadcast_current :: proc(sv: ^Server) {
	m := pause_current_message(sv)
	broadcast(sv, .Pause, net.msg_pause, &m)
}

// A new round or map: no pause owner, no waiting-room hold, and everyone's one pause back.
pause_round_reset :: proc(sv: ^Server) {
	sv.pause_owner = nil
	sv.pause_dm = false
	sv.pause_used = {}
	sv.pause_deadline = 0
	sv.pause_resume_deadline = 0
	sv.pause_resume_sent = 0
	sv.gather.map_start_hold = false
	sv.gather.map_start_deadline = 0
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
		sv.pause_resume_deadline = 0
		sv.pause_resume_sent = 0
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
	sv.pause_deadline = 0
	sv.pause_resume_deadline = 0
	sv.pause_resume_sent = 0
	if !server_paused(sv) do return
	if game.round_pause(&sv.game.round, false) {
		sv.pause_dm = false
		pause_broadcast(sv, false, net.PAUSE_NO_PLAYER, {})
		server_say_kind(sv, .Game, {}, fmt.tprintf("Game unpaused: %s left.", utils.short_string_text(&sv.players[slot].name)))
	}
}

// Each server tick: a player's !p pause auto-unpauses once its 45-second limit is reached.
// Called after the tick's clock advances (server_pump), so a pause set at sv.ticks T ends
// at sv.ticks T + 45*TICK_RATE. Admin pauses, the waiting-room DM pause and the gather
// map-start hold have no pause_deadline and are never touched here.
pause_tick :: proc(sv: ^Server) {
	if sv.pause_resume_deadline != 0 {
		if !server_paused(sv) {
			sv.pause_resume_deadline = 0
			sv.pause_resume_sent = 0
		} else if i64(sv.ticks) >= i64(sv.pause_resume_deadline) {
			if !game.round_pause(&sv.game.round, false) do return
			by_slot: u8 = net.PAUSE_NO_PLAYER
			by_name: net.Name
			if owner, has := sv.pause_owner.?; has && int(owner) < MAX_PLAYERS {
				by_slot = u8(owner)
				by_name = sv.players[owner].name
			}
			sv.pause_owner = nil
			sv.pause_dm = false
			sv.pause_deadline = 0
			sv.pause_resume_deadline = 0
			sv.pause_resume_sent = 0
			pause_broadcast(sv, false, by_slot, by_name)
			server_say_kind(sv, .Game, {}, "Game resumed.")
			return
		} else {
			remaining := (sv.pause_resume_deadline - sv.ticks + game.TICK_RATE - 1) / game.TICK_RATE
			seconds := u8(clamp(remaining, 1, 255))
			if seconds != sv.pause_resume_sent {
				sv.pause_resume_sent = seconds
				pause_broadcast_current(sv)
			}
			return
		}
	}
	if sv.pause_deadline == 0 || sv.pause_owner == nil do return
	if sv.gather.enabled && sv.gather.map_start_hold do return
	if !server_paused(sv) do return
	if i64(sv.ticks) < i64(sv.pause_deadline) {
		remaining := (sv.pause_deadline - sv.ticks + game.TICK_RATE - 1) / game.TICK_RATE
		seconds := u8(clamp(remaining, 1, 255))
		if seconds <= 5 && seconds != sv.pause_resume_sent {
			sv.pause_resume_sent = seconds
			pause_broadcast_current(sv)
		}
		return
	}
	if !game.round_pause(&sv.game.round, false) do return
	sv.pause_owner = nil
	sv.pause_dm = false
	sv.pause_deadline = 0
	sv.pause_resume_deadline = 0
	sv.pause_resume_sent = 0
	pause_broadcast(sv, false, net.PAUSE_NO_PLAYER, {})
	server_say_kind(sv, .Game, {}, fmt.tprintf("Game auto-unpaused: the %d second pause limit was reached.", PAUSE_PLAYER_LIMIT_SECONDS))
}
