package server

import "core:fmt"
import "core:log"
import "core:strings"

import "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"

// Chat: a player's line relayed to everyone, or its team, with the sender's slot. A
// line beginning with '/' is a command: a vote, a team, a taunt, an admin's order, social
// chat or a script's; it is answered and reaches nobody else. A line beginning with '!'
// may be a pause command (!p, !up); any other '!' line is chat as before.

// A line said by the player in `slot`.
chat :: proc(sv: ^Server, slot: game.Soldier_Id, e: ^net.Event) {
	player := &sv.players[slot]
	if !player.joined do return
	b := net.buffer_reader(e.data[:e.size])
	kind: net.Msg_Kind
	m: net.Msg_Chat
	net.msg_kind(&b, &kind)
	net.msg_chat(&b, &m)
	if !net.buffer_done(&b) do return

	m.slot = slot // whatever it claimed, it is who it is
	m.name = player.name // carried with the line, so the receiver names it even before its soldier arrives whole
	m.kind = .Server
	m.color = {}
	// what the line says, without the marks round a taunt's filled-in variables (which
	// go on to the clients, for their consoles to colour): for the scripts, the commands
	// and the log
	text := unmarked(utils.short_string_text(&m.text))
	// an emote is no chat: a key does it as often as the player likes (the client keeps it
	// to one in EMOTE_COOLDOWN), and only the line's own flood check counts it
	if !is_emote(text) do player.chat_warnings += 1
	// a script hears it first, and may keep it; what the server says while it hears it
	// (the script's answer, its commands') is held, and goes after the line (chat_release)
	heard := sv.hooks.chat != nil
	sv.chat_hold = heard
	kept := heard && sv.hooks.chat(sv.hooks.user, slot, text, m.team)
	sv.chat_hold = false
	defer if heard do chat_release(sv)
	if kept do return
	// !cancel / !ff / !ffr / !p / !up: gather and pause commands, answered here and not
	// relayed. Any other '!' line falls through to ordinary chat (and to scripts, which
	// heard it above).
	if strings.has_prefix(text, "!") {
		if game.mode_is_run(sv.game.settings.mode) {
			if text == "!fail" {
				// The run mini-game's quick retry, as the old runmode script had: a fresh
				// start without a chat line reaching anyone.
				sv.suicides[slot] = Suicide_Ask{}
				return
			}
			if run_command(sv, slot, text) do return
		}
		if gather_cancel_command(sv, slot, text[1:]) do return
		if gather_forfeit_command(sv, slot, text[1:]) do return
		if pause_command(sv, slot, text[1:]) do return
	}
	if strings.has_prefix(text, "/") {
		if !admin_command(sv, slot, text[1:]) do player_command(sv, slot, text[1:])
		return
	}
	if player.muted { // its chat reaches nobody; it alone is told
		tell(sv, slot, "You are muted.")
		return
	}
	log.infof("%s%s: %s", "(team) " if m.team else "", utils.short_string_text(&player.name), text)
	if !m.team {
		broadcast(sv, .Chat, net.msg_chat, &m)
		return
	}
	team := sv.game.world.soldiers[slot].team // to the team, the sender among them
	for &other, i in sv.players {
		if other.joined && sv.game.world.soldiers[i].team == team do server_send_message(sv, other.peer, .Chat, net.msg_chat, &m)
	}
}

// `text` without the client's marks round a taunt's variables (\x01 and \x02). For this
// frame.
@(private = "file")
unmarked :: proc(text: string) -> string {
	if strings.index_any(text, "\x01\x02") < 0 do return text
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< len(text) {
		if text[i] != '\x01' && text[i] != '\x02' do strings.write_byte(&b, text[i])
	}
	return strings.to_string(b)
}

// Whether the line is an emote's command: /victory and the rest (game.TAUNT_NAMES).
@(private = "file")
is_emote :: proc(text: string) -> bool {
	if !strings.has_prefix(text, "/") do return false
	word, _ := next_word(text[1:])
	for taunt in game.TAUNT_NAMES {
		if taunt != "" && taunt == word do return true
	}
	return false
}

// The first word of `text`, and the rest past the spaces after it.
next_word :: proc(text: string) -> (word, rest: string) {
	word, _, rest = strings.partition(text, " ")
	return word, strings.trim_left(rest, " ")
}

// A command said in the chat, the first word in any case: team <n>, votemap <map>,
// votekick <player> [reason], yes, no, the taunts, kill, dm/deathmatch, friend chat
// (f/friends <message>), clan chat (c/clan <message>), faction chat (faction/fa <message>)
// and direct messages (w/pm/msg <username> <message>); else a script's, if it has one by
// that name. A leading '!' is handed to the pause commands too, so /!p and /!up work as
// well as the plain !p and !up forms chat.odin intercepts above.
player_command :: proc(sv: ^Server, slot: game.Soldier_Id, text: string) {
	if strings.has_prefix(text, "!") {
		if gather_cancel_command(sv, slot, text[1:]) do return
		if gather_forfeit_command(sv, slot, text[1:]) do return
		if pause_command(sv, slot, text[1:]) do return
	}
	word, rest := next_word(text)
	lower := strings.to_lower(word, context.temp_allocator)
	switch lower {
	case "team":
		team_command(sv, slot, rest)
	case "votemap", "votekick", "yes", "no":
		if sv.gather.enabled {
			tell(sv, slot, "Votes on this server are cast from the gather panel.")
			return
		}
		vote_command(sv, slot, word, rest)
	case "dm", "deathmatch":
		deathmatch_command(sv, slot)
	case "tabac", "smoke", "takeoff", "victory", "breakdown", "dab", "yeah", "piss", "mercy", "pwn":
		game.soldier_taunt(&sv.game.world.soldiers[slot], word)
	case "kill", "brutalkill":
		// the original's: a death by one's own hand, a kill fewer; the brutal one tears
		// the body apart. /kill waits the whole longest wave alone, without moving the
		// wave the others respawn on
		soldier := &sv.game.world.soldiers[slot]
		if !soldier.active || soldier.vitals.dead do return
		sv.suicides[slot] = Suicide_Ask{brutal = lower == "brutalkill", full_wave = true}
	case "f", "friends":
		social_friends_chat(sv, slot, rest)
	case "c", "clan":
		social_clan_chat(sv, slot, rest)
	case "faction", "fa":
		social_faction_chat(sv, slot, rest)
	case "w", "pm", "msg":
		social_dm_chat(sv, slot, rest)
	case:
		if sv.hooks.command != nil && sv.hooks.command(sv.hooks.user, slot, text) do return
		tell(sv, slot, fmt.tprintf("Unknown command: /%s", word))
	}
}

// /dm: the legacy gather waiting-room deathmatch toggle. The deployed servers refuse it
// and point at the dedicated Deathmatch server.
@(private = "file")
deathmatch_command :: proc(sv: ^Server, slot: game.Soldier_Id) {
	if !sv.gather.enabled {
		tell(sv, slot, "Deathmatch is on the dedicated Deathmatch server now.")
		return
	}
	if sv.gather.ssm_only {
		tell(sv, slot, "This server hosts Super Soldat Mates only; join the dedicated Deathmatch server.")
		return
	}
	if sv.players[slot].dm_joined {
		gather_dm_leave(sv, slot)
	} else {
		gather_dm_join(sv, slot)
	}
}

// /team <n>: the team menu's choice, the original's numbering: 1 alpha, 2 bravo, 5 to
// watch. The soldier is placed anew on it.
@(private = "file")
team_command :: proc(sv: ^Server, slot: game.Soldier_Id, rest: string) {
	if sv.gather.ssm_only {
		tell(sv, slot, "Teams are disabled on the Super Soldat Mates server.")
		return
	}
	if free_for_all_server(sv) {
		tell(sv, slot, "This is a deathmatch; everyone plays for themselves.")
		return
	}
	if sv.gather.enabled {
		tell(sv, slot, "Teams are set by the gather.")
		return
	}
	n, is_number := parse_int(rest)
	team := res_team(n)
	if !is_number || (team != .Alpha && team != .Bravo && team != .Spectator) {
		tell(sv, slot, "Teams: 1 alpha, 2 bravo, 5 spectator")
		return
	}
	player_set_team(sv, slot, team)
}

// The player in `slot` on `team`, as its /team or an admin's setteam asks: placed anew
// on it, and announced. False if it was already there.
player_set_team :: proc(sv: ^Server, slot: game.Soldier_Id, team: res.Team) -> bool {
	if sv.gather.ssm_only || free_for_all_server(sv) do return false
	player := &sv.players[slot]
	want := team
	if game.mode_is_run(sv.game.settings.mode) && want == .Bravo do want = .Alpha
	if player.chose_team && player.team == want do return false
	player.chose_team = true
	player.team = want
	player_place(sv, slot, want)
	announce_join(sv, slot)
	return true
}
