package online

// The connection to a server: the join, the round's map (here, or fetched from the
// server), the two streams, and what the server says reliably: chat, votes, the round's
// end, the map window's answers, its weapons, its scripts' texts. What it hears of the
// world goes into the game it is given; what it hears for the player is kept to be taken,
// once (line_take_*).
// What becomes of the line it says in lines (Said), for the HUD's console and the menu.
//
// A demo plays through it too (line_play, line_feed): joined with no line, its packets
// heard as the line's would be, so the world is made from them as it was.
//
//   line.odin     the line, the join, what is heard and said
//   fetch.odin    the round's map: found here by its hash, or fetched from the server
//   hwid.odin     this machine's hardware ID, for the server's bans
//   browser.odin  the server browser's list: the lobby's servers, each one asked
//   discord.odin  what I'm playing, said to the Discord app here for my profile
//
// Uses: core/network, core/game, core/http. From the C client: net/client_net.c,
// net/hwid.c, net/browser.c, net/discord.c.

import sa "core:container/small_array"
import "core:fmt"
import "core:log"
import "core:strconv"
import "core:strings"
import "core:time"

import sim "../../../core/game"
import network "../../../core/network"
import res "../../../core/resources"
import "../../../core/utils"

State :: enum {
	Off,
	Connecting, // the line asked for
	Joining,    // up, the Hello said
	Joined,     // welcomed, a slot mine
}

INBOX :: 8 // lines of chat kept between frames; past that the oldest is lost
VOICE_INBOX :: 32 // 20 ms voice frames kept between ticks; past that the oldest is lost. A ring of
// its own on the heap (line_init), not in the Line: a frame is 648 bytes, and the Line is
// held on the stack in the client's state.
SAID_KEPT :: 16

// What the line says of itself, by the colour the console gives it.
Said_Kind :: enum {
	Plain,   // the console's own
	Client,  // the client's word: joined, downloading
	Warning, // lost, refused
	Game,    // the game's: the next map
}

Said :: struct {
	text: network.Text,
	kind: Said_Kind,
}

// A text a server's script shows, in the world or on the screen, on its layer (Msg_Text).
Shown_Text :: struct {
	m:     network.Msg_Text,
	shown: bool,
	until: time.Tick, // when it goes; none, while it lasts until replaced
}

Line :: struct {
	link:        network.Link,
	state:       State,
	stream:      network.Client_Stream,
	protocol:    network.Protocol, // the wire this line speaks: NMS or Mach
	hello_extended: bool, // Mach: send this tree's extra Hello fields (false for a v0.14.0 server)
	mach_retry_plain: bool, // the extended Hello was refused; retry as a v0.14.0 client
	hello:       network.Msg_Hello, // what the Hello says of me: the name, the password, the look, the loadout
	address:     utils.Short_String(64), // the server's, as connected to
	slot:        sim.Soldier_Id, // mine, once welcomed
	round:       u16, // the round being played, as of the last Map
	map_name:    network.Map_Name, // on which map
	hostname:    network.Name, // the server's, as the Map said
	mode:        sim.Game_Mode, // what the Map said is played
	limit:       i32, // the captures that win, as the Map said
	grenades:    i32, // the grenades a soldier carries at most, as the Map said
	guns_off:    res.Weapon_Set, // the guns the server gives nobody, as the Map said
	rope:        bool, // the rope gear is allowed, as the Map said
	downroll:    bool, // the glide roll is allowed, as the Map said (sv_downroll)
	time_left:   i32, // the round's clock in ticks, as the Map said
	paused:      bool, // the server's Pause message: a player or an admin paused the game
	pause_by_slot: u8, // who paused, or network.PAUSE_NO_PLAYER for an admin
	pause_by_name: network.Name, // their name; empty for an admin
	pause_resume_seconds: u8, // !up countdown before the round resumes; 0 when not resuming
	pause_auto_resume_seconds: u8, // player's !p auto-unpause warning; 0 outside the last five seconds
	map_dir:     string, // where the round's map was found: the data's, or the downloads'
	mapped:      bool, // a Map not yet taken (line_take_map)
	fetch:       Fetch, // the round's map, while it comes from the server
	inbox:       sa.Small_Array(INBOX, network.Msg_Chat), // chat heard and not yet taken, oldest first
	voice_inbox: []network.Msg_Voice, // VOICE_INBOX frames, made by line_init: a fixed ring of voice heard and not yet taken, for the match to hand to the sound's voice engine (line_take_voice); never chat
	voice_head:  int, // the ring's oldest
	voice_count: int, // how many are in it
	voice_status: [sim.MAX_PLAYERS]network.Msg_Voice_Status, // each joined player's self-reported mic/deafen state
	vote:        network.Msg_Vote, // the vote on, kind none for none
	texts:       [network.Text_Place][network.TEXT_LAYERS]Shown_Text, // a script's texts, by place and layer
	vote_seq:    u32, // votes begun, counted: a new one is told from the last
	map_change:  Maybe(network.Msg_Map_Change), // the round's end, not yet taken
	map_reply:   network.Msg_Map_Reply, // the server's answer to the map window's last question
	map_replied: bool, // one has come since it was last taken
	weapons:     Maybe(res.Weapon_Table), // the server's numbers, for every world made for its maps
	gather:      network.Msg_Gather_State, // the gather server's queue, teams, vote and series state
	gather_pool: network.Msg_Gather_Pool, // this gather's fifteen maps, sent when it forms
	gather_known: bool, // a Gather_State has come: this is the gather server
	gather_pool_known: bool,
	gather_summary: network.Msg_Gather_Summary, // the series' player totals, for the stats screen
	gather_summary_known: bool, // a Gather_Summary has come
	gather_party: network.Msg_Gather_Party, // the waiting-room party, invites and candidates
	gather_party_known: bool, // a Gather_Party has come
	redirect: Maybe(network.Msg_Gather_Redirect), // the lobby sent us to a gather server; taken once
	ssm:        network.Msg_SSM_State, // the waiting room's Super Soldat Mates state, as the server last said
	ssm_known:  bool, // an SSM_State has come: this server runs SSM
	ssm_frame:  network.Msg_SSM_Frame, // the latest fighting frame, while a match exists
	ssm_frame_known: bool, // an SSM_Frame has come
	playback:    bool, // a demo plays: joined with no line
	said:        sa.Small_Array(SAID_KEPT, Said), // for the HUD's console, oldest first; the oldest goes when full
	status:      Said, // the last thing said, for the menu
	// Told of every message the line brings, before it is heard: a demo records them.
	tap:         proc(user: rawptr, data: []u8, kind: network.Msg_Kind),
	tap_user:    rawptr,
}

// Once per program; false if ENet wouldn't start.
line_init :: proc(n: ^Line) -> bool {
	line_init_common(n)
	return network.net_init()
}

// A second line beside the main one (a queued player's waiting-room server): the network
// itself is already up, so only the line's own state is made.
line_init_extra :: proc(n: ^Line) {
	line_init_common(n)
}

@(private = "file")
line_init_common :: proc(n: ^Line) {
	n^ = {}
	network.client_stream_init(&n.stream)
	n.voice_inbox = make([]network.Msg_Voice, VOICE_INBOX)
}

line_shutdown :: proc(n: ^Line) {
	line_shutdown_common(n)
	network.net_shutdown()
}

line_shutdown_extra :: proc(n: ^Line) {
	line_shutdown_common(n)
}

@(private = "file")
line_shutdown_common :: proc(n: ^Line) {
	network.net_close(&n.link)
	fetch_stop(&n.fetch)
	network.client_stream_destroy(&n.stream)
	delete(n.voice_inbox)
	n.voice_inbox = nil
	n.voice_head, n.voice_count = 0, 0
}

// No pause, and no pauser.
@(private = "file")
line_clear_pause :: proc(n: ^Line) {
	n.paused = false
	n.pause_by_slot = network.PAUSE_NO_PLAYER
	n.pause_by_name = {}
	n.pause_resume_seconds = 0
	n.pause_auto_resume_seconds = 0
}

// The line to `address` (host:port, the port the game's own if none), saying `hello`
// once it is up. A line already open is closed first.
line_connect :: proc(n: ^Line, address: string, hello: network.Msg_Hello, protocol: network.Protocol = .NMS, extended := true) {
	line_disconnect(n)
	host, port := address_parse(address)
	n.hello = hello
	n.protocol = protocol
	n.hello_extended = protocol == .Mach && extended
	n.mach_retry_plain = false
	n.stream.protocol = protocol
	if !network.net_connect_protocol(&n.link, host, port, protocol) {
		say(n, .Warning, "Couldn't connect to %s:%d", host, port)
		return
	}
	n.state = .Connecting
	n.slot = 0
	n.round = 0
	n.mode = .CTF
	n.mapped = false
	n.map_change = nil
	n.map_replied = false
	n.weapons = nil // a new server says its own
	n.vote = {}
	n.texts = {}
	n.gather = {}
	n.gather_pool = {}
	n.gather_known = false
	n.gather_pool_known = false
	n.gather_summary = {}
	n.gather_summary_known = false
	n.gather_party = {}
	n.gather_party_known = false
	n.redirect = nil
	line_ssm_clear(n)
	line_clear_pause(n)
	sa.clear(&n.inbox)
	line_voice_clear(n)
	n.voice_status = {}
	utils.short_string_set(&n.address, fmt.tprintf("%s:%d", host, port))
	say(n, .Plain, "Connecting to %s...", utils.short_string_text(&n.address))
}

// A server as it is given to join: host:port/password, the password and its slash only
// when the server asks one. The password is all after the first slash: an address has
// none of its own.
target_split :: proc(target: string) -> (address, password: string, has_password: bool) {
	trimmed := strings.trim_space(target)
	if slash := strings.index_byte(trimmed, '/'); slash >= 0 {
		return strings.trim_space(trimmed[:slash]), trimmed[slash + 1:], true
	}
	return trimmed, "", false
}

// The address and password as one, the other way.
target_join :: proc(address, password: string, allocator := context.temp_allocator) -> string {
	if password == "" do return strings.clone(address, allocator)
	return strings.concatenate({address, "/", password}, allocator)
}

line_disconnect :: proc(n: ^Line) {
	line_clear_pause(n)
	n.redirect = nil
	line_voice_clear(n) // voice frames don't outlive the line
	n.voice_status = {}
	line_ssm_clear(n) // nor does the fighting minigame
	n.mapped = false // nor does a Map waiting to be taken
	n.gather_pool_known = false
	n.map_change = nil
	sa.clear(&n.inbox)
	if n.playback {
		n.playback = false
		n.state = .Off
		n.vote = {}
		n.texts = {}
		n.gather_known = false
		n.gather_summary = {}
		n.gather_summary_known = false
		n.gather_party = {}
		n.gather_party_known = false
		return
	}
	if n.link.host == nil do return
	eats_log(n)
	network.net_close(&n.link)
	n.state = .Off
	n.vote = {}
	n.texts = {}
	n.gather_known = false
	n.gather_summary = {}
	n.gather_summary_known = false
	n.gather_party = {}
	n.gather_party_known = false
	fetch_stop(&n.fetch)
	say(n, .Plain, "Disconnected")
}

// The texts the server's scripts show at `place` now: those whose time is up are gone.
line_texts :: proc(n: ^Line, place: network.Text_Place, allocator := context.temp_allocator) -> []network.Msg_Text {
	now := time.tick_now()
	shown := make([dynamic]network.Msg_Text, 0, 16, allocator)
	for &text in n.texts[place] {
		if !text.shown do continue
		if text.until != {} && time.tick_diff(text.until, now) >= 0 {
			text.shown = false
			continue
		}
		append(&shown, text.m)
	}
	return shown[:]
}

// Welcomed: a slot mine, on a server or in a demo.
line_joined :: proc(n: ^Line) -> bool {
	return n.state == .Joined
}

// Joined to a server, with a line to say things down: not a demo playing.
line_live :: proc(n: ^Line) -> bool {
	return n.state == .Joined && !n.playback
}

// Everything the line has right now. Snapshots go into `game`, the world of the round's
// map, with me as `n.slot`; none are taken while there is no such world.
line_poll :: proc(n: ^Line, game: ^sim.Game) {
	e: network.Event
	for n.link.host != nil && network.net_poll(&n.link, &e, 0) != .None {
		switch e.kind {
		case .None:
		case .Connect:
			hello_say(n)
		case .Disconnect:
			say(n, .Warning, "Connection timeout" if n.state == .Connecting else "Connection problem")
			network.net_close(&n.link)
			n.state = .Off
			line_voice_clear(n) // no voice from a line that is gone
			line_ssm_clear(n)
			fetch_stop(&n.fetch)
			return
		case .Message:
			if n.protocol != .Mach && n.tap != nil do n.tap(n.tap_user, e.data[:e.size], e.msg)
			if n.protocol != .Mach {
				heard(n, game, e.data[:e.size])
				continue
			}
			// Mach: extension packets hold a current-wire message; core kinds are
			// translated before the current handlers see them, and the streams read
			// themselves.
			if e.msg == .Mach_Extension {
				if inner := network.mach_unwrap_extension(e.data[:e.size]); inner != nil {
					heard(n, game, inner)
				}
				continue
			}
			if e.msg == .Snapshot {
				if n.state == .Joined && n.round != 0 && !n.mapped && !fetch_busy(&n.fetch) && game != nil {
					network.client_stream_hear(&n.stream, game, n.slot, e.data[:e.size])
				}
				continue
			}
			translated: [network.MTU]u8
			bytes := network.mach_to_nms_message(e.msg, e.data[:e.size], translated[:])
			if bytes != nil do heard(n, game, bytes)
		}
		if n.mach_retry_plain && n.protocol == .Mach {
			n.mach_retry_plain = false
			address := strings.clone(utils.short_string_text(&n.address), context.temp_allocator)
			line_connect(n, address, n.hello, .Mach, false)
			return
		}
	}
}

// A message as the line would bring it, heard as one: a demo's.
line_feed :: proc(n: ^Line, game: ^sim.Game, data: []u8) {
	heard(n, game, data)
}

// A demo's playback: joined as `slot`, with no line; what the demo recorded comes in by
// line_feed, and nothing goes out. line_disconnect ends it.
line_play :: proc(n: ^Line, slot: sim.Soldier_Id) {
	line_disconnect(n)
	n.playback = true
	n.state = .Joined
	n.slot = slot
	n.round = 0
	n.mode = .CTF
	n.mapped = false
	n.map_change = nil
	n.map_replied = false
	n.weapons = nil
	n.vote = {}
	n.texts = {}
	n.gather = {}
	n.gather_pool = {}
	n.gather_known = false
	n.gather_pool_known = false
	n.gather_summary = {}
	n.gather_summary_known = false
	n.gather_party = {}
	n.gather_party_known = false
	n.redirect = nil
	line_ssm_clear(n)
	line_clear_pause(n)
	n.vote_seq = 0
	n.hostname = {}
	n.protocol = .NMS
	n.stream.protocol = .NMS
	sa.clear(&n.inbox)
	line_voice_clear(n)
	utils.short_string_set(&n.address, "demo")
}

// A Map came (a join, a new round): once, true, with the round, its map and where it is
// set, for the world to be made anew for it. The streams start over from that round.
line_take_map :: proc(n: ^Line) -> bool {
	if !n.mapped do return false
	n.mapped = false
	return true
}

// Whether a Map waits to be taken: a world can be made.
line_has_map :: proc(n: ^Line) -> bool {
	return n.mapped && !fetch_busy(&n.fetch)
}

// The lobby's redirect, once: where to reconnect for the gather.
line_take_redirect :: proc(n: ^Line) -> (m: network.Msg_Gather_Redirect, ok: bool) {
	if redirect, has := n.redirect.?; has {
		n.redirect = nil
		return redirect, true
	}
	return
}

// Whether the lobby's redirect is waiting to be taken (the gather is starting).
line_redirect_pending :: proc(n: ^Line) -> bool {
	return n != nil && n.redirect != nil
}

// A line that waited in the hub: the chat, the server's lines and a round change that
// were for a screen that wasn't there are let go as the match opens, so they don't flash
// in the console or replay on the first frame.
line_hub_clear :: proc(n: ^Line) {
	if n == nil do return
	sa.clear(&n.inbox)
	sa.clear(&n.said)
	n.map_change = nil
	line_voice_clear(n)
}

// A line of chat heard, oldest first. False when there is none.
line_take_chat :: proc(n: ^Line) -> (chat: network.Msg_Chat, ok: bool) {
	if sa.len(n.inbox) == 0 do return
	chat = sa.get(n.inbox, 0)
	sa.ordered_remove(&n.inbox, 0)
	return chat, true
}

// A 20 ms voice frame heard from another player, oldest first. False when there is none.
// The match gives it to the sound's voice engine to mix or, with voice chat off, drops it.
line_take_voice :: proc(n: ^Line) -> (voice: network.Msg_Voice, ok: bool) {
	if n.voice_count == 0 || len(n.voice_inbox) == 0 do return
	voice = n.voice_inbox[n.voice_head]
	n.voice_head = (n.voice_head + 1) % len(n.voice_inbox)
	n.voice_count -= 1
	return voice, true
}

// The voice ring let go of: what was heard is forgotten with the line, the round or the
// demo playing.
@(private = "file")
line_voice_clear :: proc(n: ^Line) {
	n.voice_head, n.voice_count = 0, 0
}

// A voice frame into the ring: full, the oldest is lost, as chat's is.
@(private = "file")
line_voice_push :: proc(n: ^Line, m: network.Msg_Voice) {
	capacity := len(n.voice_inbox)
	if capacity == 0 do return
	if n.voice_count == capacity {
		n.voice_head = (n.voice_head + 1) % capacity
		n.voice_count -= 1
	}
	at := (n.voice_head + n.voice_count) % capacity
	n.voice_inbox[at] = m
	n.voice_count += 1
}

// The round is over (the original's MapChange): once, with the map coming.
line_take_map_change :: proc(n: ^Line) -> (change: network.Msg_Map_Change, ok: bool) {
	change, ok = n.map_change.?
	n.map_change = nil
	return
}

// What the line said since this was last asked, oldest first, for the console.
line_take_said :: proc(n: ^Line) -> (said: Said, ok: bool) {
	if sa.len(n.said) == 0 do return
	said = sa.get(n.said, 0)
	sa.ordered_remove(&n.said, 0)
	return said, true
}

// The map window's question: the name of the server's `index`-th map. The answer lands
// in `n.map_reply` (line_take_map_reply, once per answer).
line_map_query :: proc(n: ^Line, index: int) {
	if !line_live(n) || index < 0 do return
	m := network.Msg_Map_Query{index = u16(index)}
	line_send(n, .Map_Query, network.msg_map_query, &m)
}

line_take_map_reply :: proc(n: ^Line) -> bool {
	if !n.map_replied do return false
	n.map_replied = false
	return true
}

// A line of chat to the server, which says it to everyone, or the team, me among them;
// `taunt` for one a bind said (a taunt, a radio call), which a player's mute lets
// through. False if there is no server to say it to.
line_say :: proc(n: ^Line, text: string, team, taunt: bool) -> bool {
	if !line_live(n) do return false
	m := network.Msg_Chat{slot = n.slot, team = team, taunt = taunt}
	utils.short_string_set(&m.text, text)
	return line_send(n, .Chat, network.msg_chat, &m)
}

// One 20 ms voice frame to the server, which relays it to the players allowed to hear me
// (everyone in the lobby, waiting room and deathmatch; my teammates in a team game or
// gather; the server enforces it). Unreliable, and only while joined to a real server:
// false before the Welcome, in a demo, or off any line. `seq` counts my frames, increasing.
line_voice_send :: proc(n: ^Line, seq: u16, data: []u8) -> bool {
	if !line_live(n) || len(data) != network.VOICE_FRAME_BYTES do return false
	m := network.Msg_Voice{slot = u8(n.slot), seq = seq}
	copy(m.data[:], data)
	return line_send(n, .Voice, network.msg_voice, &m)
}

// My microphone/deafen state to the server; it is reliably relayed to the other clients.
line_voice_status_send :: proc(n: ^Line, mic_muted, deafened: bool) -> bool {
	if !line_live(n) do return false
	m := network.Msg_Voice_Status{slot = u8(n.slot), present = true, mic_muted = mic_muted, deafened = deafened}
	return line_send(n, .Voice_Status, network.msg_voice_status, &m)
}

// After my tick: my decisions among its events, and my state, to the server. Nothing
// while the round's map is still coming, nor of a soldier the server hasn't placed.
line_tick :: proc(n: ^Line, game: ^sim.Game) {
	if !line_live(n) || fetch_busy(&n.fetch) do return
	network.client_stream_collect(&n.stream, game, n.slot)
	me := &game.world.soldiers[n.slot]
	if !me.active do return
	buf: [network.MTU]u8
	if state := network.client_stream_state(&n.stream, me, buf[:]); state != nil {
		network.protocol_send_raw(n.protocol, n.link.peer, .Client_State, state)
	}
}

// What the ticks said goes out now, not a tick late.
line_flush :: proc(n: ^Line) {
	network.net_flush(&n.link)
}

// The server's weapons onto `game` (a world just made for its map), if it has said any.
line_weapons_apply :: proc(n: ^Line, game: ^sim.Game) {
	weapons, heard := n.weapons.?
	if !heard do return
	game.settings.weapons = weapons
	game.resources.weapons = sim.weapons_make(weapons)
}

// The round's clock as the Map told it onto `game`, a world just made for it: the
// server's from the first frame, not the game's own default, till the snapshots say.
line_clock_apply :: proc(n: ^Line, game: ^sim.Game) {
	game.round.time_left = n.time_left
}

// My round trip, and how much it varies, in milliseconds; none with no line.
line_jitter :: proc(n: ^Line) -> int {
	if !line_live(n) || n.link.peer == nil do return 0
	return int(network.peer_jitter(n.link.peer))
}

// ---------------------------------------------------------------------------------

// host:port, or a host alone on the game's own port.
address_parse :: proc(address: string) -> (host: string, port: u16) {
	trimmed := strings.trim_space(address)
	host, port = trimmed, network.DEFAULT_PORT
	if colon := strings.last_index_byte(trimmed, ':'); colon >= 0 {
		host = trimmed[:colon]
		if n, ok := strconv.parse_uint(trimmed[colon + 1:], 10); ok && n > 0 && n <= 65535 do port = u16(n)
	}
	if host == "" do host = "127.0.0.1"
	return
}

@(private = "file")
hello_say :: proc(n: ^Line) {
	hello := n.hello
	hello.version = network.protocol_version(n.protocol)
	hello.hwid = hwid() // this machine's, for the server's bans and mutes
	line_send(n, .Hello, network.msg_hello, &hello)
	n.state = .Joining
}

// One message to the server by this line's protocol. A Mach line is this tree's client,
// so it uses the extension dialect.
line_send :: proc(n: ^Line, kind: network.Msg_Kind, routine: proc(b: ^network.Buffer, m: ^$M), m: ^M) -> bool {
	return network.protocol_send_message(n.protocol, n.hello_extended, n.link.peer, kind, routine, m)
}

// A line said of the line: for the console, the menu and the log.
@(private = "package")
say :: proc(n: ^Line, kind: Said_Kind, format: string, args: ..any) {
	said := Said{kind = kind}
	text := fmt.tprintf(format, ..args)
	utils.short_string_set(&said.text, text)
	if sa.len(n.said) == SAID_KEPT do sa.ordered_remove(&n.said, 0)
	sa.append(&n.said, said)
	n.status = said
	log.info(text)
}

// A message from the server, by its kind.
@(private = "file")
heard :: proc(n: ^Line, game: ^sim.Game, data: []u8) {
	b := network.buffer_reader(data)
	kind: network.Msg_Kind
	network.msg_kind(&b, &kind)
	if !network.buffer_ok(&b) do return
	#partial switch kind {
	case .Welcome:
		m: network.Msg_Welcome
		network.msg_welcome(&b, &m)
		if !network.buffer_done(&b) do return
		n.slot = m.slot
		n.state = .Joined
		say(n, .Client, "Connection accepted to %s", utils.short_string_text(&n.address))
	case .Map:
		m: network.Msg_Map
		network.msg_map(&b, &m)
		if !network.buffer_done(&b) do return
		eats_log(n) // the round's that ends, on its own map, before they are let go of
		n.round = m.round
		n.map_name = m.map_name
		n.hostname = m.hostname
		n.mode = m.mode
		n.limit = i32(m.limit)
		n.grenades = i32(m.grenades)
		n.guns_off = m.guns_off
		n.rope = m.rope
		n.downroll = m.downroll
		n.time_left = i32(min(m.time_left, u32(max(i32))))
		if game != nil {
			game.settings.mode = m.mode
			game.settings.capture_limit = i32(m.limit)
			game.settings.max_grenades = i32(m.grenades)
			game.settings.guns_off = m.guns_off
			game.settings.rope = m.rope
			game.settings.downroll = m.downroll
		}
		n.texts = {} // the new world has none of the old's
		line_voice_clear(n) // nor the old round's voices
		line_clear_pause(n) // a stale pause does not outlive its map; a Pause follows if one is on
		network.client_stream_reset(&n.stream, m.round)
		// the world is made of the map here, or of the server's once it has come, and its
		// own art with it; a demo plays on whatever copy of its map is here
		fetch_map(n, &m)
	case .Mach_Map_Info:
		// The current Map's fields after Mach's old Map: the world already began with the
		// old one, so only what it couldn't carry is taken.
		m: network.Msg_Map
		network.msg_map(&b, &m)
		if !network.buffer_done(&b) do return
		n.mode = m.mode
		n.limit = i32(m.limit)
		n.grenades = i32(m.grenades)
		n.guns_off = m.guns_off
		n.rope = m.rope
		n.downroll = m.downroll
		n.time_left = i32(min(m.time_left, u32(max(i32))))
	case .Map_Art:
		m: network.Msg_Map_Art
		network.msg_map_art(&b, &m)
		if network.buffer_done(&b) do fetch_art_told(n, &m)
	case .Map_Part:
		m := new(network.Msg_Map_Part, context.temp_allocator)
		network.msg_map_part(&b, m)
		if network.buffer_done(&b) do fetch_part(n, m)
	case .Map_Change: // the round is over: said as the original's ClientHandleMapChange says it
		m: network.Msg_Map_Change
		network.msg_map_change(&b, &m)
		if !network.buffer_done(&b) do return
		n.map_change = m
		say(n, .Game, "Next map: %s", utils.short_string_text(&m.map_name))
	case .Weapons: // kept for the worlds to come, and taken by this one at once
		m := new(network.Msg_Weapons, context.temp_allocator)
		network.msg_weapons(&b, m)
		if !network.buffer_done(&b) do return
		n.weapons = m.weapons
		if game != nil do line_weapons_apply(n, game)
	case .Gather_Pool:
		m: network.Msg_Gather_Pool
		network.msg_gather_pool(&b, &m)
		if !network.buffer_done(&b) do return
		n.gather_pool = m
		n.gather_pool_known = true
	case .Gather_State:
		m: network.Msg_Gather_State
		network.msg_gather_state(&b, &m)
		if !network.buffer_done(&b) do return
		n.gather = m
		n.gather_known = true
	case .Gather_Summary:
		m: network.Msg_Gather_Summary
		network.msg_gather_summary(&b, &m)
		if !network.buffer_done(&b) do return
		n.gather_summary = m
		n.gather_summary_known = true
	case .Gather_Party:
		m: network.Msg_Gather_Party
		network.msg_gather_party(&b, &m)
		if !network.buffer_done(&b) do return
		n.gather_party = m
		n.gather_party_known = true
	case .Gather_Redirect:
		m: network.Msg_Gather_Redirect
		network.msg_gather_redirect(&b, &m)
		if !network.buffer_done(&b) do return
		n.redirect = m
		say(n, .Plain, "Gather starting: moving to %s", utils.short_string_text(&m.address))
	case .SSM_State:
		m: network.Msg_SSM_State
		network.msg_ssm_state(&b, &m)
		if !network.buffer_done(&b) do return
		n.ssm = m
		n.ssm_known = true
		// No frame while the lobby waits: a previous match's last frame is not this state's.
		if m.phase == .Waiting || m.phase == .Inactive do n.ssm_frame_known = false
	case .SSM_Frame:
		m: network.Msg_SSM_Frame
		network.msg_ssm_frame(&b, &m)
		if !network.buffer_done(&b) do return
		n.ssm_frame = m
		n.ssm_frame_known = true
	case .Pause:
		m: network.Msg_Pause
		network.msg_pause(&b, &m)
		if !network.buffer_done(&b) do return
		if m.paused {
			n.paused = true
			n.pause_by_slot = m.by_slot
			n.pause_by_name = m.by_name
			n.pause_resume_seconds = m.resume_seconds
			n.pause_auto_resume_seconds = m.auto_resume_seconds
		} else {
			line_clear_pause(n)
		}
	case .Map_Reply:
		m: network.Msg_Map_Reply
		network.msg_map_reply(&b, &m)
		if !network.buffer_done(&b) do return
		n.map_reply = m
		n.map_replied = true
	case .Denied:
		m: network.Msg_Denied
		network.msg_denied(&b, &m)
		if network.buffer_done(&b) {
			text := utils.short_string_text(&m.reason)
			say(n, .Warning, "Denied: %s", text)
			if n.protocol == .Mach && n.hello_extended && strings.contains(text, "couldn't be read") {
				n.mach_retry_plain = true
			}
		}
	case .Vote:
		m: network.Msg_Vote
		network.msg_vote(&b, &m)
		if !network.buffer_done(&b) do return
		if m.kind != .None && (n.vote.kind == .None || n.vote.target != m.target) do n.vote_seq += 1
		n.vote = m
	case .Text:
		m: network.Msg_Text
		network.msg_text(&b, &m)
		if !network.buffer_done(&b) do return
		shown := m.text.length > 0 || m.clock
		n.texts[m.place][m.layer] = {m = m, shown = shown}
		if shown && m.seconds > 0 do n.texts[m.place][m.layer].until = time.tick_add(time.tick_now(), time.Duration(m.seconds) * time.Second)
	case .Chat:
		m: network.Msg_Chat
		network.msg_chat(&b, &m)
		if !network.buffer_done(&b) do return
		// v0.14.0's Chat has no sender name; take it from the roster if it has come.
		if slot, is_player := m.slot.?; is_player && m.name.length == 0 && int(slot) < sim.MAX_PLAYERS {
			m.name = n.stream.names[slot]
		}
		if sa.len(n.inbox) == INBOX do sa.ordered_remove(&n.inbox, 0) // full: the oldest is lost
		sa.append(&n.inbox, m)
	case .Voice:
		m: network.Msg_Voice
		network.msg_voice(&b, &m)
		if !network.buffer_done(&b) do return
		if m.slot == u8(n.slot) do return // the server never sends my own frame back
		line_voice_push(n, m)
	case .Voice_Status:
		m: network.Msg_Voice_Status
		network.msg_voice_status(&b, &m)
		if !network.buffer_done(&b) || int(m.slot) >= len(n.voice_status) do return
		if m.present {
			n.voice_status[m.slot] = m
		} else {
			n.voice_status[m.slot] = {}
		}
	case .Snapshot:
		if n.state == .Joined && n.round != 0 && !n.mapped && !fetch_busy(&n.fetch) && game != nil {
			network.client_stream_hear(&n.stream, game, n.slot, data)
		}
	}
}

// A gather action to the server: join or leave its queue, vote for a map, pick an honour
// or dishonour target (a roster slot, or GATHER_HONOUR_NONE to clear the pick), or say
// ready. False if there is no live server to tell.
line_gather_action :: proc(n: ^Line, action: network.Gather_Action, map_index: u8 = 0, target: u8 = network.GATHER_HONOUR_NONE) -> bool {
	if !line_live(n) do return false
	m := network.Msg_Gather_Action{action = action, map_index = map_index, target = target}
	return line_send(n, .Gather_Action, network.msg_gather_action, &m)
}

// An SSM action to the server: join, leave or toggle practice. Reliable; only while
// joined to a real server (not before the Welcome, not in a demo). SSM is movement-only,
// so the old fighter/power fields ride as their defaults and are ignored by the server.
line_ssm_action :: proc(n: ^Line, action: network.SSM_Action_Kind) -> bool {
	if !line_live(n) do return false
	m := network.Msg_SSM_Action{action = action}
	return line_send(n, .SSM_Action, network.msg_ssm_action, &m)
}

// One tick's fighting input (the held direction, button and extra jet/prone bits),
// unreliable. Only while joined, while a match is being fought, and only for the two
// fighters of that match: spectators, the waiting champion and the queue send nothing.
line_ssm_input :: proc(n: ^Line, dir, buttons: u8, extra := u8(0), aim_x := f32(0), aim_y := f32(0)) -> bool {
	if !line_live(n) || !n.ssm_known || !n.ssm.active do return false
	#partial switch n.ssm.phase {
	case .Countdown, .Fighting:
	case .Inactive, .Waiting, .Round_End, .Match_End:
		return false
	}
	slot := u8(n.slot)
	participant := slot == n.ssm.champion.slot || slot == n.ssm.challenger.slot
	if n.ssm.roster_count > 0 {
		participant = false
		for i in 0 ..< min(int(n.ssm.roster_count), network.SSM_MAX_FIGHTERS) {
			if n.ssm.roster[i].slot == slot do participant = true
		}
	}
	if !participant do return false
	m := network.Msg_SSM_Input{dir = dir, buttons = buttons, extra = extra, aim_x = aim_x, aim_y = aim_y}
	return line_send(n, .SSM_Input, network.msg_ssm_input, &m)
}

// The fighting minigame's state let go of: a new line, a lost line, a demo playing. No
// roles, no frame: the next server's state says what it runs.
@(private = "file")
line_ssm_clear :: proc(n: ^Line) {
	n.ssm = {}
	n.ssm_known = false
	n.ssm_frame = {}
	n.ssm_frame_known = false
}

// Each frame: what the corrections of the others still have to show eases away, nine
// tenths of it `seconds` after each (none at all with 0). `dt` is the frame's seconds.
line_smooth :: proc(n: ^Line, dt, seconds: f32) {
	network.client_stream_smooth(&n.stream, dt, seconds)
}

// Before my tick: the server's word of the tick on show onto `game`, the view kept
// `interp` ticks behind the newest snapshot at least.
line_begin_tick :: proc(n: ^Line, game: ^sim.Game, interp: int) {
	network.client_stream_begin_tick(&n.stream, game, n.slot, interp)
}

// Nothing heard of the soldier in `slot` for a while: its keys are let go.
line_quiet :: proc(n: ^Line, slot: sim.Soldier_Id) -> bool {
	return network.client_stream_quiet(&n.stream, slot)
}

Stream_Stats :: network.Client_Stream_Stats
Eat_Stats :: network.Eat_Stats
eats_total :: network.eats_total

// The round's eats, to the log, if I hit anyone in it: my hits on my screen the server
// never awarded, and why (network.eats_said), to measure the line by.
@(private = "file")
eats_log :: proc(n: ^Line) {
	s := n.stream.eats.stats
	if s.hits == 0 && s.unseen == 0 do return
	log.infof("eats this round on %s: %s", utils.short_string_text(&n.map_name), network.eats_said(s))
}

// My hits on my screen this round, and the eats among them (eats_log).
line_eats :: proc(n: ^Line) -> network.Eat_Stats {
	return n.stream.eats.stats
}

// What the stream has seen of the line, counted.
line_stats :: proc(n: ^Line) -> Stream_Stats {
	return n.stream.stats
}
