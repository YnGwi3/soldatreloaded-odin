package server

import "core:fmt"
import "core:log"
import "core:time"

import "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"
import "../../core/bots"
import "lists"

// Who is on the line, by slot, which is the soldier's index. A peer that connects is
// nobody until its Hello; a Hello with the right version and a free slot makes it a
// player with a soldier, told by Welcome with its slot and the tick, and by Map of the
// round; anything else is Denied and dropped. A peer that leaves frees its slot unless
// a running gather holds it for its account to reconnect to.
//
// A bot holds a slot too: a soldier the server plays itself, with a name on the roster
// and no peer. It is placed with the players each round, its name goes in the
// snapshots, and its chat is relayed as a player's; what it does each tick is the bots'
// (core/bots), not the line's.

// Why a player is being cut off, for the word of its leaving.
Kick_Why :: enum {
	None,
	Voted,
	Console,
	Flooding,
	Banned,
}

Player :: struct {
	peer:           net.Peer, // nil: the slot is free, unless a bot's
	joined:         bool,     // Hello accepted: it has a soldier
	bot:            bool,     // the server's own player: a soldier and a name, no peer
	name:           net.Name,
	chose_team:     bool,     // said /team; a spectator until it does
	team:           res.Team, // what it said
	messages:       int,      // heard from it this second (MessagesASecNum)
	flood_warnings: int,      // seconds it was heard from too often; one forgiven every five minutes (FloodWarnings)
	chat_warnings:  int,      // lines of chat outstanding; one forgiven a second (ChatWarnings)
	admin:          bool,     // may run the admin commands: on the config's admins, or logged in with the admin password
	muted:          bool,     // its chat reaches nobody (the config's mutes)
	hwid:           net.Hwid, // its machine's hardware ID, as its Hello said it; empty for none
	mach_extended:  bool,     // a Mach client that sends the current extensions (this tree's client)
	account_id:     i64,      // its platform account; 0 for a guest on a public server
	account_name:   net.Name, // the account's username (without clan tag), for profile links
	mmr:            i32,      // the account's MMR, as the gather balances and updates it
	mmr_mu:         f64,      // the account's TrueSkill mean (gather rating)
	mmr_sigma:      f64,      // the account's TrueSkill uncertainty
	gather_queued:  bool,     // in the gather queue
	gather_in_match: bool,    // one of the six in the gather being played (or just finished)
	gather_captain: bool,     // its team's captain for this gather
	reserved:       bool,     // its gather seat is held while disconnected; it can reconnect to the match
	dm_joined:      bool,     // in the gather server's idle deathmatch waiting room
	voice_last:     u32,      // tick its last voice frame arrived
	voice_on:       bool,     // it has sent voice recently (shown as a mic in the gather roster)
	voice_mic_muted: bool,    // the player says their microphone is muted
	voice_deafened:  bool,    // the player says their voice chat is deafened
	kick_why:       Kick_Why, // set before the kick; the leaving is announced by it
}

// Whether the slot has a player in it: a person joined, or a bot.
player_present :: proc(player: ^Player) -> bool {
	return player.joined || player.bot
}

// The slot a peer was given.
slot_of :: proc(sv: ^Server, peer: net.Peer) -> (game.Soldier_Id, bool) {
	for &player, i in sv.players {
		if player.peer == peer && peer != nil do return game.Soldier_Id(i), true
	}
	return 0, false
}

// A slot with no peer and no soldier.
@(private = "file")
free_slot :: proc(sv: ^Server) -> (game.Soldier_Id, bool) {
	for &player, i in sv.players {
		if player.peer == nil && !player.bot && !player.reserved && !sv.game.world.soldiers[i].active do return game.Soldier_Id(i), true
	}
	return 0, false
}

// `name` as `slot` may hold it: as said, unless another player or bot holds it already,
// then with the first "(j)" nobody holds, the name cut to make room for it
// (NetworkServerConnection.pas ServerHandlePlayerInfo: LeftStr(name, 22 - Length(j))).
@(private = "file")
unique_name :: proc(sv: ^Server, slot: game.Soldier_Id, name: net.Name) -> net.Name {
	name := name
	base := utils.short_string_text(&name)
	held := name
	for j := 1; ; j += 1 {
		taken := false
		for &player, i in sv.players {
			if game.Soldier_Id(i) != slot && (player.joined || player.bot) && utils.short_string_text(&player.name) == utils.short_string_text(&held) {
				taken = true
				break
			}
		}
		if !taken do return held
		suffix := fmt.tprintf("(%d)", j)
		held = utils.short_string(net.NAME_LEN, fmt.tprintf("%s%s", base[:min(len(base), net.NAME_LEN - len(suffix))], suffix))
	}
}

players_count :: proc(sv: ^Server) -> (n: int) {
	for &player in sv.players do n += int(player.joined)
	return
}

// ---------------------------------------------------------------------------------
// Saying things

// Whether a peer is this tree's Mach client (and so can read extension packets). NMS
// peers don't need it; v0.14.0 clients are false.
peer_mach_extended :: proc(sv: ^Server, peer: net.Peer) -> bool {
	for &player in sv.players {
		if player.peer == peer && peer != nil do return player.mach_extended
	}
	return false
}

// One message to a peer by this server's protocol.
server_send_message :: proc(sv: ^Server, peer: net.Peer, kind: net.Msg_Kind, routine: proc(b: ^net.Buffer, m: ^$M), m: ^M) -> bool {
	extended := peer_mach_extended(sv, peer)
	return net.protocol_send_message(sv.options.protocol, extended, peer, kind, routine, m)
}

// Bytes already built for this server's protocol (the streams).
server_send_raw :: proc(sv: ^Server, peer: net.Peer, kind: net.Msg_Kind, bytes: []u8) -> bool {
	return net.protocol_send_raw(sv.options.protocol, peer, kind, bytes)
}

// A message built once and sent to every joined player.
broadcast :: proc(sv: ^Server, kind: net.Msg_Kind, routine: proc(b: ^net.Buffer, m: ^$M), m: ^M) {
	for &player in sv.players {
		if player.joined do server_send_message(sv, player.peer, kind, routine, m)
	}
}

// A line of the server's chat held: to everyone, or to `to` alone.
Held_Chat :: struct {
	to: Maybe(Slot),
	m:  net.Msg_Chat,
}

// The server's line `m`, to everyone or to `to`, held instead if a script is hearing a
// player's line (chat_hold): what the script says back to it comes after it. True if
// held.
@(private = "file")
chat_held :: proc(sv: ^Server, m: ^net.Msg_Chat, to: Maybe(Slot) = nil) -> bool {
	if !sv.chat_hold do return false
	append(&sv.chat_held, Held_Chat{to, m^})
	return true
}

// What the server held while a script heard a player's line, sent now, in order.
chat_release :: proc(sv: ^Server) {
	sv.chat_hold = false
	for &held in sv.chat_held {
		if slot, one := held.to.?; one {
			if sv.players[slot].joined do server_send_message(sv, sv.players[slot].peer, .Chat, net.msg_chat, &held.m)
		} else {
			broadcast(sv, .Chat, net.msg_chat, &held.m)
		}
	}
	clear(&sv.chat_held)
}

// A line from the server itself to everyone, of a kind the client colours: who came,
// who went, a vote, the game's word.
announce :: proc(sv: ^Server, kind: net.Chat_Kind, text: string) {
	m := net.Msg_Chat{kind = kind}
	utils.short_string_set(&m.text, text)
	if !chat_held(sv, &m) do broadcast(sv, .Chat, net.msg_chat, &m)
}

// A line from the server to one player: an answer to its command. Nothing to a bot.
tell :: proc(sv: ^Server, slot: game.Soldier_Id, text: string) {
	player := &sv.players[slot]
	if !player.joined do return
	m := net.Msg_Chat{kind = .Server} // "*SERVER*: ", as ServerSendStringMessage from 255
	utils.short_string_set(&m.text, text)
	if !chat_held(sv, &m, slot) do server_send_message(sv, player.peer, .Chat, net.msg_chat, &m)
}

// The server's own chat to everyone, shown as "*SERVER*: text".
server_say :: proc(sv: ^Server, text: string) {
	log.infof("*SERVER*: %s", text)
	announce(sv, .Server, text)
}

// A line of `kind` to everyone, or to the one player in `slot`. `color` is a script
// line's own (Script); alpha 0 leaves the choice to the client.
server_say_kind :: proc(sv: ^Server, kind: net.Chat_Kind, color: utils.Rgba, text: string) {
	log.info(text)
	m := net.Msg_Chat{kind = kind, color = color}
	utils.short_string_set(&m.text, text)
	if !chat_held(sv, &m) do broadcast(sv, .Chat, net.msg_chat, &m)
}

server_say_to :: proc(sv: ^Server, slot: game.Soldier_Id, kind: net.Chat_Kind, color: utils.Rgba, text: string) {
	player := &sv.players[slot]
	if !player.joined do return
	m := net.Msg_Chat{kind = kind, color = color}
	utils.short_string_set(&m.text, text)
	if !chat_held(sv, &m, slot) do server_send_message(sv, player.peer, .Chat, net.msg_chat, &m)
}

// A line of chat from the player in `slot` (a bot's), to everyone.
say_as :: proc(sv: ^Server, slot: game.Soldier_Id, text: string) {
	if text == "" do return
	log.infof("%s: %s", utils.short_string_text(&sv.players[slot].name), text)
	m := net.Msg_Chat{slot = slot, name = sv.players[slot].name}
	utils.short_string_set(&m.text, text)
	broadcast(sv, .Chat, net.msg_chat, &m)
}

// Who came, as the original's client says it: by the team it came to.
announce_join :: proc(sv: ^Server, slot: game.Soldier_Id) {
	name := utils.short_string_text(&sv.players[slot].name)
	#partial switch sv.game.world.soldiers[slot].team {
	case .Alpha:     announce(sv, .Alpha, fmt.tprintf("%s has joined alpha team", name))
	case .Bravo:     announce(sv, .Bravo, fmt.tprintf("%s has joined bravo team", name))
	case .Spectator: announce(sv, .Spectator, fmt.tprintf("%s has joined as spectator", name))
	case:            announce(sv, .Enter, fmt.tprintf("%s has joined the game", name))
	}
}

@(private = "file")
announce_leave :: proc(sv: ^Server, name: string, team: res.Team, why: Kick_Why) {
	switch {
	case why == .Voted:    announce(sv, .Client, fmt.tprintf("%s has been voted to leave the game", name))
	case why == .Console:  announce(sv, .Client, fmt.tprintf("%s has been kicked from console", name))
	case why == .Flooding: announce(sv, .Client, fmt.tprintf("%s has been kicked for flooding", name))
	case why == .Banned:   announce(sv, .Client, fmt.tprintf("%s has been banned from playing", name))
	case team == .Alpha:   announce(sv, .Alpha, fmt.tprintf("%s has left alpha team", name))
	case team == .Bravo:   announce(sv, .Bravo, fmt.tprintf("%s has left bravo team", name))
	case team == .Spectator: announce(sv, .Spectator, fmt.tprintf("%s has left spectators", name))
	case:                  announce(sv, .Enter, fmt.tprintf("%s has left the game", name))
	}
}

// ---------------------------------------------------------------------------------
// Coming and going

// A peer told why not, and cut off once it has heard.
deny :: proc(sv: ^Server, peer: net.Peer, reason: string) {
	m: net.Msg_Denied
	utils.short_string_set(&m.reason, reason)
	server_send_message(sv, peer, .Denied, net.msg_denied, &m)
	net.net_flush(&sv.link)
	net.peer_disconnect_later(peer)
	log.infof("denied a join: %s", reason)
}

// Whether this is a pure free-for-all deathmatch: every player joins the free-for-all
// team, and alpha/bravo selection has no meaning. Gathers and the old public lobby keep
// their own team flow.
free_for_all_server :: proc(sv: ^Server) -> bool {
	return sv.settings.mode == .Deathmatch && !sv.gather.enabled && !sv.gather.lobby
}

// The team a newcomer joins: the emptier of alpha and bravo.
team_for :: proc(sv: ^Server) -> res.Team {
	alpha, bravo := 0, 0
	for &soldier in sv.game.world.soldiers {
		if !soldier.active do continue
		alpha += int(soldier.team == .Alpha)
		bravo += int(soldier.team == .Bravo)
	}
	return .Bravo if bravo < alpha else .Alpha
}

// A Hello: the version first, so another version's Hello, read wrong past it, is told
// why; then the password, the bans, and a slot.
hello :: proc(sv: ^Server, peer: net.Peer, e: ^net.Event) {
	b := net.buffer_reader(e.data[:e.size])
	kind: net.Msg_Kind
	m: net.Msg_Hello
	version: u16 = net.VERSION
	if sv.options.protocol == .Mach {
		kind = net.mach_kind_read(&b)
		net.mach_msg_hello(&b, &m, true)
		version = net.MACH_VERSION
	} else {
		net.msg_kind(&b, &kind)
		net.msg_hello(&b, &m)
	}
	if kind != .Hello || m.version != version {
		deny(sv, peer, fmt.tprintf("version %d, but this server is version %d", m.version, version))
		return
	}
	if !net.buffer_done(&b) {
		deny(sv, peer, "a Hello that couldn't be read")
		return
	}
	hwid, _ := lists.hwid_parse(utils.short_string_text(&m.hwid)) // none, or not one, is empty
	if password := server_password(sv); password != "" && utils.short_string_text(&m.password) != password {
		deny(sv, peer, "wrong password")
		return
	}
	account: Gather_Account
	account_ok := false
	token := utils.short_string_text(&m.token)
	if sv.gather.enabled && !sv.gather.lobby {
		if !gather_authenticate(sv, token, &account) {
			reason := "this is the gather server: sign in to your Soldat Reloaded account first"
			if sv.gather.ssm_only do reason = "this is the Super Soldat Mates server: sign in to your Soldat Reloaded account first"
			deny(sv, peer, reason)
			return
		}
		account_ok = true
	} else if (sv.gather.lobby || sv.gather.stats_enabled) && token != "" && gather_authenticate(sv, token, &account) {
		account_ok = true
	}
	if account_ok && account.banned_at != 0 {
		reason := "Your account is banned from playing."
		if account.ban_reason != "" do reason = fmt.tprintf("%s Reason: %s", reason, account.ban_reason)
		deny(sv, peer, reason)
		return
	}
	if account_ok {
		for &other in sv.players {
			if other.joined && other.account_id == account.id {
				deny(sv, peer, "this account is already connected")
				return
			}
		}
	}
	if sv.gather.worker && !gather_worker_login_allowed(sv, account.id if account_ok else 0) {
		reason := "no gather is assigned to this server; queue from the public lobby"
		if sv.gather.lobby_address != "" {
			reason = fmt.tprintf("no gather is assigned here; return to the public lobby at %s", sv.gather.lobby_address)
		}
		deny(sv, peer, reason)
		return
	}
	if _, said := slot_of(sv, peer); said do return // said hello twice
	host := net.peer_address(peer)
	if ban, banned := lists.lists_banned(&sv.lists, host, utils.short_string_text(&hwid), time.to_unix_seconds(time.now())); banned {
		deny(sv, peer, fmt.tprintf("You have been banned on this server. Reason: %s", utils.short_string_text(&ban.reason)))
		return
	}
	occupied := 0
	for &other in sv.players do if player_present(&other) do occupied += 1
	if occupied >= int(sv.max_players) {
		deny(sv, peer, "the server is full")
		return
	}
	reconnecting := false
	slot: game.Soldier_Id
	if sv.gather.enabled {
		if reserved_slot, reserved := gather_reserved_slot(sv, account.id); reserved {
			slot, reconnecting = reserved_slot, true
		}
	}
	free := false
	if !reconnecting {
		slot, free = free_slot(sv)
		if !free {
			deny(sv, peer, "the server is full")
			return
		}
	}

	player := &sv.players[slot]
	mach_extended := m.mach_extended
	if reconnecting {
		// The gather has held this seat and team for the disconnected account.
		player.peer = peer
		player.joined = true
		player.reserved = false
		player.bot = false
		player.hwid = hwid
		player.admin = lists.lists_admin(&sv.lists, host)
		player.muted = lists.lists_muted(&sv.lists, host, utils.short_string_text(&hwid))
		player.kick_why = .None
		player.mach_extended = mach_extended
		player.messages, player.flood_warnings, player.chat_warnings = 0, 0, 0
	} else {
		player^ = {peer = peer, joined = true, hwid = hwid, mach_extended = mach_extended, admin = lists.lists_admin(&sv.lists, host), muted = lists.lists_muted(&sv.lists, host, utils.short_string_text(&hwid))}
	}
	player.voice_mic_muted = false
	player.voice_deafened = false
	sv.pause_used[slot] = false // a new occupant has its own one pause this round
	name := m.name if m.name.length != 0 else utils.short_string(net.NAME_LEN, "Player")
	if account_ok {
		player.account_id = account.id
		utils.short_string_set(&player.account_name, account.username)
		if sv.gather.enabled && !reconnecting {
			player.mmr = account.mmr
			player.mmr_mu = account.mmr_mu
			player.mmr_sigma = account.mmr_sigma
		}
		name = utils.short_string(net.NAME_LEN, gather_display_name(account))
	}
	player.name = unique_name(sv, slot, name)
	if game.mode_is_run(sv.game.settings.mode) {
		// A run has no opposing team: everyone runs together and cannot hurt anyone.
		player.chose_team = true
		player.team = .Alpha
	} else if free_for_all_server(sv) {
		// A deathmatch has no alpha/bravo choice: join the free-for-all at once.
		player.chose_team = true
		player.team = .None
	}
	net.server_stream_init(&sv.streams[slot], sv.round, sv.options.protocol)
	sv.streams[slot].event_ack = net.wire_queue_present(&sv.words) // what happened before it came is nobody's news
	soldier := &sv.game.world.soldiers[slot]
	soldier.player.look = m.look
	soldier.player.bot = false
	soldier.loadout = {primary = m.primary, secondary = m.secondary, gear = m.gear}
	soldier.tally = {} // the slot's last occupant's tally is not its
	place(sv, slot)

	welcome := net.Msg_Welcome{slot = slot, tick = sv.game.world.tick}
	server_send_message(sv, peer, .Welcome, net.msg_welcome, &welcome)
	tell_weapons(sv, peer) // the weapons as this server has them, before the world they are used in
	tell_map(sv, peer)     // joining is hearing of the round
	if game.mode_is_run(sv.game.settings.mode) && sv.gather.stats_enabled && !account_ok {
		tell(sv, slot, "Sign in on the Gather page to have your run times entered on the global leaderboards.")
	}
	if _, ended := sv.game.round.phase.(game.Ended); ended do tell_map_change(sv, peer) // and of its end, if it is ending
	sv.vote.answer[slot] = false
	// Ordinary servers keep the original two-minute wait after joining. A run server has
	// no clock to change its map, so its first !vote may start at once; starting one still
	// sets VOTE_COOLDOWN_TICKS below for the next.
	sv.vote_cooldown[slot] = -1 if game.mode_is_run(sv.game.settings.mode) else VOTE_COOLDOWN_TICKS
	if sv.vote.kind != .None do tell_vote(sv, peer)
	sv.last_joined = slot
	if sv.gather.enabled do gather_hello(sv, slot, m.queue_only)
	if sv.gather.ssm_only {
		// The dedicated Super Soldat Mates server puts every signed-in joiner straight
		// into the free-for-all; leaving through the SSM screen keeps the empty lobby
		// joinable again (ssm_deactivate).
		ssm_join(sv, slot, .Hadouken, .Shoryuken)
		ssm_tell_state(sv, peer)
	}
	if sv.gather.lobby && account_ok {
		if redirect_address, found := gather_lobby_reconnect_redirect(sv, account.id); found {
			m: net.Msg_Gather_Redirect
			m.address = redirect_address
			utils.short_string_set(&m.note, "Reconnecting to your running gather.")
			server_send_message(sv, peer, .Gather_Redirect, net.msg_gather_redirect, &m)
		}
	}
	voice_status_broadcast(sv, slot, true)
	voice_status_sync(sv, peer)
	log.infof("%s joined as %d from %s", utils.short_string_text(&player.name), slot, lists.whom_text(host, utils.short_string_text(&hwid)))
	if reconnecting do server_say_kind(sv, .Game, {}, fmt.tprintf("%s reconnected to the gather.", utils.short_string_text(&player.name)))
	if sv.hooks.joined != nil do sv.hooks.joined(sv.hooks.user, slot)
	// After its Welcome and Map (and the gather state), so the client doesn't clear this as
	// part of starting the map: a player joining a paused round is told it stands.
	if server_paused(sv) do pause_tell(sv, peer)
}

// The name a gather shows for an account: its clan tag (when it has one), a space, then
// the account name. The tag itself may contain spaces and symbols.
gather_display_name :: proc(account: Gather_Account) -> string {
	if account.clan_tag != "" do return fmt.tprintf("%s %s", account.clan_tag, account.username)
	return account.username
}

// A player's soldier on `team`: alive on its spawn, or a spectator, present on the
// roster and nowhere else. What it held goes back at the things' next turn.
player_place :: proc(sv: ^Server, slot: game.Soldier_Id, team: res.Team) {
	game.soldier_place(sv.game, slot, team, remote = !sv.players[slot].bot) // a player's keys move it and it tells what it fires; a bot is played here
}

// The team a player is placed on: what it chose, and a spectator until it has.
place :: proc(sv: ^Server, slot: game.Soldier_Id) {
	player := &sv.players[slot]
	if free_for_all_server(sv) {
		player.chose_team = true
		player.team = .None
	}
	team := player.team if player.chose_team else .Spectator
	if game.mode_is_run(sv.game.settings.mode) && team == .Bravo do team = .Alpha
	player_place(sv, slot, team)
}

// A soldier leaving the world, as the original's TSprite.Kill has it: the flag it
// carried falls where it is.
@(private = "file")
soldier_leave :: proc(sv: ^Server, slot: game.Soldier_Id) {
	soldier := &sv.game.world.soldiers[slot]
	sv.game.world.spawns_set[slot] = nil // the slot's next player is placed as any other
	if !soldier.active do return
	if soldier.carrying.held != nil do game.things_ask(&sv.game.world, game.Let_Go{slot})
	soldier.active = false
}

// A peer gone: its slot freed, its leaving said as the original's client says it: a
// kick by its reason, else by the team left.
leave :: proc(sv: ^Server, peer: net.Peer) {
	slot, known := slot_of(sv, peer)
	if !known do return
	player := &sv.players[slot]
	team := sv.game.world.soldiers[slot].team
	if player.joined {
		log.infof("%s left", utils.short_string_text(&player.name))
		soldier_leave(sv, slot)
	}
	// the target of a kick vote leaving before it is decided (NetworkServerConnection.pas):
	// barred five minutes, and the vote is over; else it ran on against the slot, and
	// whoever came into it next could be the one kicked
	if sv.vote.kind == .Kick && sv.vote.slot == slot {
		player_ban(sv, slot, VOTE_LEFT_BAN_SECONDS, "Vote Kicked (Left game)")
		vote_end(sv, false)
	}
	kept := player.name // the slot is cleared below, and the name with it
	name := utils.short_string_text(&kept)
	joined, why := player.joined, player.kick_why
	reserved := false
	if sv.gather.enabled do reserved = gather_player_left(sv, slot)
	pause_player_left(sv, slot)
	if reserved {
		// Keep the gather roster position, account, team and stats; the seat can only be
		// reclaimed by this account until the gather ends.
		player.peer = nil
		player.joined = false
		player.reserved = true
		player.bot = false
		player.admin = false
		player.muted = false
		player.hwid = {}
		player.kick_why = .None
		player.messages, player.flood_warnings, player.chat_warnings = 0, 0, 0
	} else {
		player^ = {}
	}
	if joined do voice_status_broadcast(sv, slot, false)
	if !joined do return
	announce_leave(sv, name, team, why)
	if sv.hooks.left != nil do sv.hooks.left(sv.hooks.user, slot, name)
}

// A player put off the server: told why, and cut off. The slot frees as the line closes.
player_kick :: proc(sv: ^Server, slot: game.Soldier_Id, reason: string) {
	player := &sv.players[slot]
	if player.peer == nil do return
	log.infof("%s kicked: %s", utils.short_string_text(&player.name), reason)
	deny(sv, player.peer, reason)
}

// Kick connected players whose accounts the admin panel has banned from playing. This
// is the live enforcement for players already in a match or queue; the Hello handler
// above refuses them at the door. The shared accounts table is checked twice a second.
account_bans_poll :: proc(sv: ^Server) {
	if sv.gather.db.conn == nil do return
	if sv.ticks % u32(2 * game.TICK_RATE) != 0 do return
	any := false
	for &player in sv.players {
		if player.joined && player.account_id != 0 {
			any = true
			break
		}
	}
	if !any do return
	stmt, prepared := gdb_prepare(sv.gather.db.conn, `SELECT id, ban_reason FROM accounts WHERE banned_at != 0`)
	if !prepared || stmt == nil do return
	defer gdb_finalize(stmt)
	for {
		row, ok := gdb_step(stmt)
		if !ok || !row do break
		id := gdb_col_i64(stmt, 0)
		reason := gdb_col_text(stmt, 1)
		for &player, i in sv.players {
			if !player.joined || player.account_id != id || player.peer == nil do continue
			text := "Your account is banned from playing."
			if reason != "" do text = fmt.tprintf("%s Reason: %s", text, reason)
			player.kick_why = .Banned
			player_kick(sv, game.Soldier_Id(i), text)
		}
	}
}

// The player in `slot` barred by address and machine for `seconds` (0 for ever), with a
// reason the next Hello from it is denied with; on the ban list.
player_ban :: proc(sv: ^Server, slot: game.Soldier_Id, seconds: i64, reason: string) {
	player := &sv.players[slot]
	if player.peer == nil do return
	expires := time.to_unix_seconds(time.now()) + seconds if seconds > 0 else 0
	lists.lists_ban(&sv.lists, net.peer_address(player.peer), utils.short_string_text(&player.hwid), expires, utils.short_string_text(&player.name), reason)
}

// ---------------------------------------------------------------------------------
// Bots

// A bot into a free slot, placed on `team` (the emptier side when it isn't alpha or
// bravo) and announced: its slot, or nothing when full.
// The soldier is the server's to play: not remote, marked a bot.
player_add_bot :: proc(sv: ^Server, profile: ^res.Bot_Profile, team: res.Team) -> (slot: game.Soldier_Id, ok: bool) {
	slot = free_slot(sv) or_return
	team := team
	if free_for_all_server(sv) {
		team = .None
	} else if team != .Alpha && team != .Bravo {
		team = team_for(sv)
	}

	player := &sv.players[slot]
	player^ = {bot = true, chose_team = true, team = team, name = utils.short_string(net.NAME_LEN, utils.short_string_text(&profile.name))}
	player.name = unique_name(sv, slot, player.name if player.name.length != 0 else utils.short_string(net.NAME_LEN, "Bot"))
	soldier := &sv.game.world.soldiers[slot]
	soldier.player.look = bots.profile_look(profile)
	soldier.player.bot = true
	soldier.loadout = {primary = profile.favourite, secondary = profile.secondary}
	soldier.tally = {}
	place(sv, slot)
	log.infof("%s joined as %d (bot)", utils.short_string_text(&player.name), slot)
	announce_join(sv, slot)
	if sv.hooks.joined != nil do sv.hooks.joined(sv.hooks.user, slot)
	return slot, true
}

// The bot in `slot` leaves: its soldier gone, its slot free, its leaving announced.
player_remove_bot :: proc(sv: ^Server, slot: game.Soldier_Id) {
	player := &sv.players[slot]
	if !player.bot do return
	soldier := &sv.game.world.soldiers[slot]
	team := soldier.team
	soldier_leave(sv, slot)
	soldier.player.bot = false
	bots.bots_detach(&sv.bots, slot)
	if sv.vote.kind == .Kick && sv.vote.slot == slot do vote_end(sv, false) // a kick vote against it is over
	kept := player.name // the slot is cleared below, and the name with it
	name := utils.short_string_text(&kept)
	player^ = {}
	log.infof("%s left (bot)", name)
	announce_leave(sv, name, team, .None)
	if sv.hooks.left != nil do sv.hooks.left(sv.hooks.user, slot, name)
}
