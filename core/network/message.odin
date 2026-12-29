package network

import "../game"
import res "../resources"
import "../utils"

// The messages: their kinds, which go reliably, and one routine each that reads and
// writes it. Every message begins with its kind. Whether it goes reliably is the
// kind's to say (RELIABLE), never a call site's: state (the client's, the snapshot) is
// sent over and over, unreliably, a lost one replaced by the next; news goes once, in
// order. The two streams' messages are stream.odin's.

// The two wire protocols a server can speak. NMS is this tree's own wire (VERSION);
// Mach is v0.14.0's wire (MACH_VERSION). A server speaks one of them, chosen when it
// starts, and a client chooses which one it joins with.
Protocol :: enum u8 {
	NMS,
	Mach,
}

VERSION :: 58 // of the NMS wire: a client of another can't join
MACH_VERSION :: 9 // of the Mach wire: v0.14.0's
DEFAULT_PORT :: 23073

protocol_version :: proc(protocol: Protocol) -> u16 {
	return MACH_VERSION if protocol == .Mach else VERSION
}

protocol_name :: proc(protocol: Protocol) -> string {
	return "Mach" if protocol == .Mach else "NMS"
}

NAME_LEN :: 32
Name :: utils.Short_String(NAME_LEN) // a player's (room for a clan tag + account name)
Clan_Name :: utils.Short_String(32) // a clan's
Password :: utils.Short_String(32) // the server's
Token :: utils.Short_String(64)    // an account session token, from the platform
Gather_Address :: utils.Short_String(64) // a gather match server's address, host:port
Hwid :: utils.Short_String(11)     // a player's hardware ID, eleven hex digits; empty for none
Text :: utils.Short_String(128)    // a line of chat, a reason
Map_Name :: utils.Short_String(64)
Reason :: utils.Short_String(26)   // a kick vote's (the original's REASON_CHARS)
MAP_HASH_SIZE :: 32                // a map's .pms, SHA-256
Map_Art_Path :: utils.Short_String(96) // a map's art file, from the map's own folder: "scenery-gfx/tree.png"
Shown_Text :: utils.Short_String(64) // a text a script shows in the world or on the screen

Msg_Kind :: enum u8 {
	Invalid,
	Hello,        // client -> server: the version, the name and the password
	Welcome,      // server -> client: the slot, and the tick
	Denied,       // server -> client: why not
	Chat,         // either way: a line said, to everyone or the team; commands and votes too
	Map,          // server -> client: the map to play and the round's number: on joining, and each round
	Client_State, // client -> server, every tick: the owned half (stream.odin)
	Snapshot,     // server -> client, every tick: everyone's halves (stream.odin)
	Vote,         // server -> client: a vote begun (for the HUD), or over (kind none)
	Map_Change,   // server -> client: the round is over; the next map, and the ticks until it
	Map_Query,    // client -> server: the name of the server's map list's n-th map, for the map window
	Map_Reply,    // server -> client: that name, and how many the list holds
	Weapons,      // server -> client: the weapons' numbers, on joining and as they change
	Map_Fetch,    // client -> server: parts of the round's map, which it lacks
	Map_Part,     // server -> client: a part of it
	Map_Art,      // server -> client: one of the round's map's own art files, after its Map
	Text,         // server -> client: a script's text shown in the world or on the screen, or taken away
	Gather_Pool,  // server -> client: the gather map pool, on joining a gather server
	Gather_State, // server -> client: queue, teams, votes, series score and timer
	Gather_Action,// client -> server: join or leave the queue, or vote for a map
	Gather_Summary, // server -> client: the series' player stats, for the post-gather screen
	Pause,        // server -> client: a player or admin paused or unpaused the match
	Gather_Party, // server -> client: the waiting-room party, invites and candidates
	Voice,        // either way: one 20 ms voice frame, unreliable
	SSM_Action,  // client -> server: join, leave or pick a fighter
	SSM_State,   // server -> client: the SSM queue, champion, match and result
	SSM_Frame,   // server -> client: the fighting frame, unreliable
	SSM_Input,   // client -> server: a fighting input state, unreliable
	Gather_Redirect, // server -> client: the lobby sent this player to a gather match server
	// Mach-only: a packet in v0.14's wire carrying one of the current messages as an
	// extension (used only between this tree's client and a Mach server).
	Mach_Extension,
	// Mach-only: the map's current-wire fields the v0.14.0 Map message lacks.
	Mach_Map_Info,
	Voice_Status, // either way: whether a joined player mutes their microphone or deafens
}

// Every kind but the two streams, which are state sent anew every tick; so a kind added
// goes reliably unless it is said otherwise here.
RELIABLE :: ~bit_set[Msg_Kind]{.Invalid, .Client_State, .Snapshot, .Voice, .SSM_Frame, .SSM_Input}

// The kind, first in every message; reading one past the table, or Invalid, is bad.
msg_kind :: proc(b: ^Buffer, kind: ^Msg_Kind) {
	net_enum(b, kind)
	if b.reading && kind^ == .Invalid do b.bad = true
}

// A message built into `buf`: its kind, then its body by `routine`. The bytes to send,
// or nothing if it didn't fit.
build :: proc(buf: []u8, kind: Msg_Kind, routine: proc(b: ^Buffer, m: ^$M), m: ^M) -> []u8 {
	kind := kind
	b := buffer_writer(buf)
	msg_kind(&b, &kind)
	routine(&b, m)
	return buffer_written(&b) if buffer_ok(&b) else nil
}

// ---------------------------------------------------------------------------------

Msg_Hello :: struct {
	version:   u16,
	name:      Name,
	password:  Password,   // the server's, or empty
	look:      game.Look,  // how the player dresses its soldier, for the game
	primary:   res.Weapon, // the loadout of its first placing
	secondary: res.Weapon,
	gear:      res.Gear,
	token:     Token,      // the account's session token, or empty; public servers ignore it
	hwid:      Hwid,       // the machine's, for the server's bans and mutes; last, after what a version check needs
	queue_only: bool,      // JOIN PUBLIC GATHER's auto-queue connection: don't enter the lobby deathmatch automatically
	mach_extended: bool,   // set when a Mach Hello carried its trailing extension fields (not on the wire itself)
}

msg_hello :: proc(b: ^Buffer, m: ^Msg_Hello) {
	net_u16(b, &m.version)
	net_string(b, &m.name)
	net_string(b, &m.password)
	fields_serialize(b, LOOK_FIELDS, &m.look, nil)
	net_enum(b, &m.primary)
	net_enum(b, &m.secondary)
	net_enum(b, &m.gear)
	net_string(b, &m.token)
	net_string(b, &m.hwid)
	net_bool(b, &m.queue_only)
}

Msg_Welcome :: struct {
	slot: game.Soldier_Id,
	tick: u32,
}

msg_welcome :: proc(b: ^Buffer, m: ^Msg_Welcome) {
	net_slot(b, &m.slot)
	net_u32(b, &m.tick)
}

Msg_Denied :: struct {
	reason: Text,
}

msg_denied :: proc(b: ^Buffer, m: ^Msg_Denied) {
	net_string(b, &m.reason)
}

// The kinds of line the server itself says: the original's colour classes for them
// (Constants.pas *_MESSAGE_COLOR), which the client colours as the original does.
Chat_Kind :: enum u8 {
	Server,    // its own chat, said as "*SERVER*: "
	Enter,     // who came and went, with no team
	Alpha,     // who came to and left alpha
	Bravo,     // bravo
	Spectator, // the spectators
	Client,    // who was cut off: kicked
	Game,      // the game's word
	Vote,      // a vote's
	Script,    // a server script's, in the script colour, or one of its own choosing
}

Msg_Chat :: struct {
	slot:  Maybe(game.Soldier_Id), // who said it; nil for the server, whose lines are of `kind`
	name:  Name,                   // the sender's, carried with the line so it never waits on the snapshot roster; a player's only (slot set)
	team:  bool,                   // a player's, to its team alone
	taunt: bool,                   // a player's said by a bind (a taunt, a radio call), not typed: a mute lets it through
	kind:  Chat_Kind,              // the server's; nothing for a player's
	color: utils.Rgba,             // a script line's own colour, carried for Script alone; alpha 0 for the script colour
	text:  Text,
}

msg_chat :: proc(b: ^Buffer, m: ^Msg_Chat) {
	net_maybe_slot(b, &m.slot)
	if _, player := m.slot.?; player do net_string(b, &m.name) // a player's line brings the sender's name
	net_bool(b, &m.team)
	net_bool(b, &m.taunt)
	net_enum(b, &m.kind)
	if m.kind == .Script {
		for &channel in m.color do net_u8(b, &channel)
	}
	net_string(b, &m.text)
}

// The map to play and the round it begins, for a client to make its world anew; the
// streams of that round follow, stamped with its number, and those of another round are
// dropped. Joining is hearing of the first.
Msg_Map :: struct {
	round:    u16,
	map_name: Map_Name,
	hostname: Name,              // the server's, for the scoreboard
	mode:     game.Game_Mode,    // capture the flag, or deathmatch
	limit:    u16,               // the captures that win the round; for a run, its route revision
	grenades: u8,                // the grenades a soldier carries at most: none, and no grenade kits, for 0
	guns_off: res.Weapon_Set,    // the guns the server gives nobody, for the weapons menu
	rope:     bool,              // the rope gear is allowed (sv_rope): the weapons menu offers the boots row
	downroll: bool,              // the glide roll is allowed (sv_downroll)
	hash:     [MAP_HASH_SIZE]u8, // the map's .pms, SHA-256: a copy with another isn't this map; zeros for any
	art:      u8,                // its own art files, a Map_Art each to follow
	time_left: u32,              // the round's clock as it stands, in ticks: the HUD's until the snapshots say
}

msg_map :: proc(b: ^Buffer, m: ^Msg_Map) {
	net_u16(b, &m.round)
	net_string(b, &m.map_name)
	net_string(b, &m.hostname)
	net_enum(b, &m.mode)
	net_u16(b, &m.limit)
	net_u8(b, &m.grenades)
	off := transmute(u32)m.guns_off
	net_u32(b, &off)
	m.guns_off = transmute(res.Weapon_Set)off
	net_bool(b, &m.rope)
	net_bool(b, &m.downroll)
	for &byte in m.hash do net_u8(b, &byte)
	net_u8(b, &m.art)
	net_u32(b, &m.time_left)
}

// A map the client lacks comes from the server, its .pms and its own art, a file at a time
// (`file` 0 the .pms, i + 1 the art's i-th, as its Map_Art numbered it), each in parts:
// the client asks for `count` of them from `part` on, keeping a few in flight, and the
// server sends each. Both name the round, so a fetch of a map since changed is dropped.
MAP_PART :: 1000               // the bytes of a part, but the last
MAP_MAX :: 64 * 1024 * 1024    // the largest map sent
MAP_FETCH_MAX :: 64            // the parts one fetch asks for, at most
MAP_ART_MAX :: 254              // the art files a map offers, at most: `file` is a byte

Msg_Map_Fetch :: struct {
	round:       u16,
	file:        u8,
	part, count: u32,
}

msg_map_fetch :: proc(b: ^Buffer, m: ^Msg_Map_Fetch) {
	net_u16(b, &m.round)
	net_u8(b, &m.file)
	net_range(b, &m.part, MAP_MAX / MAP_PART)
	net_range(b, &m.count, MAP_FETCH_MAX)
}

Msg_Map_Part :: struct {
	round: u16,
	file:  u8,
	total: u32, // the file's bytes
	part:  u32,
	size:  u16, // this part's bytes
	data:  [MAP_PART]u8,
}

msg_map_part :: proc(b: ^Buffer, m: ^Msg_Map_Part) {
	net_u16(b, &m.round)
	net_u8(b, &m.file)
	net_range(b, &m.total, MAP_MAX)
	net_range(b, &m.part, MAP_MAX / MAP_PART)
	size := u32(m.size)
	net_range(b, &size, MAP_PART)
	m.size = u16(size)
	for i in 0 ..< m.size {
		if !buffer_ok(b) do break
		net_u8(b, &m.data[i])
	}
}

// One of the round's map's own art files, by where it goes in the map's folder, for a
// client to have or fetch: told after the Map, as many as it said, `index` from 0.
Msg_Map_Art :: struct {
	round: u16,
	index: u8,
	path:  Map_Art_Path,
	size:  u32,
	hash:  [MAP_HASH_SIZE]u8, // SHA-256
}

msg_map_art :: proc(b: ^Buffer, m: ^Msg_Map_Art) {
	net_u16(b, &m.round)
	net_u8(b, &m.index)
	net_string(b, &m.path)
	net_range(b, &m.size, MAP_MAX)
	for &byte in m.hash do net_u8(b, &byte)
}

// A vote as the HUD shows it: what is voted on and by whom, and how long it has. The
// votes themselves are chat: /votemap, /votekick, /yes and /no, which the server reads.
Vote_Kind :: enum u8 {
	None,
	Kick,
	Map,
}

Msg_Vote :: struct {
	kind:    Vote_Kind,
	target:  Map_Name, // the map, or the player's name
	starter: Name,
	reason:  Reason,   // a kick's, as typed
	seconds: u16,
}

msg_vote :: proc(b: ^Buffer, m: ^Msg_Vote) {
	net_enum(b, &m.kind)
	net_string(b, &m.target)
	net_string(b, &m.starter)
	net_string(b, &m.reason)
	net_u16(b, &m.seconds)
}

// The round is over (the original's MapChange): the world stands frozen with the
// scoreboard up for `counter` ticks, then `map` is played. Sent as the countdown begins,
// and to whoever joins during it.
Msg_Map_Change :: struct {
	counter: u16,
	map_name: Map_Name,
}

msg_map_change :: proc(b: ^Buffer, m: ^Msg_Map_Change) {
	net_u16(b, &m.counter)
	net_string(b, &m.map_name)
}

// The escape menu's map window pages through the server's own list of maps (the
// original's MapsList), one name at a time: the client asks for the n-th, the server
// answers with it and the list's length.
Msg_Map_Query :: struct {
	index: u16,
}

msg_map_query :: proc(b: ^Buffer, m: ^Msg_Map_Query) {
	net_u16(b, &m.index)
}

Msg_Map_Reply :: struct {
	index, count: u16,
	map_name:     Map_Name,
}

msg_map_reply :: proc(b: ^Buffer, m: ^Msg_Map_Reply) {
	net_u16(b, &m.index)
	net_u16(b, &m.count)
	net_string(b, &m.map_name)
}

// The weapons' numbers the server's game plays by, every weapon's, in a message of its
// own (18 weapons of 14 numbers fit a datagram). A client plays by them. Sent by its
// fields (fields.odin), so a number added to res.Weapon_Stats goes with the rest.
Msg_Weapons :: struct {
	weapons: res.Weapon_Table,
}

msg_weapons :: proc(b: ^Buffer, m: ^Msg_Weapons) {
	fields_serialize(b, WEAPONS_FIELDS, m, nil)
}

// A text a server script shows, as OpenSoldat's WorldText and BigText: at a place in the
// world, or on the screen (at a place in the 640 by 480 view the HUD is laid out in,
// stretched across a wide one), its middle there. Each place has its layers, which a
// client keeps: a layer said again is replaced, and an empty text (with no clock) takes it
// away. It stays `seconds`, or with 0 until it is replaced or the round ends; a new Map
// takes every layer away. `scale` is of the big messages' lettering. With a clock, the
// text is followed by the time from the world's tick `clock_from` on, which the client
// counts itself: a timer that runs smoothly with no word from the server.
TEXT_LAYERS :: 256

Text_Place :: enum u8 {
	World,
	Screen,
}

Msg_Text :: struct {
	place:      Text_Place,
	layer:      u8,
	text:       Shown_Text,
	pos:        utils.Vec2,
	color:      utils.Rgba,
	scale:      f32,
	seconds:    u16,
	clock:      bool,
	clock_from: u32,
}

msg_text :: proc(b: ^Buffer, m: ^Msg_Text) {
	net_enum(b, &m.place)
	net_u8(b, &m.layer)
	net_string(b, &m.text)
	net_vec2(b, &m.pos)
	for &channel in m.color do net_u8(b, &channel)
	net_f32(b, &m.scale)
	net_u16(b, &m.seconds)
	net_bool(b, &m.clock)
	if m.clock do net_u32(b, &m.clock_from)
}

// ---------------------------------------------------------------------------------
// Gathers: one 3v3 match at a time on a server started with -gather.

GATHER_POOL_MAX :: 15
GATHER_ROSTER_MAX :: 6
GATHER_HONOUR_NONE :: 0xFF
GATHER_MVP_NONE :: 0xFF
PAUSE_NO_PLAYER :: 0xFF
PAUSE_MAP_START :: u8(254) // the gather's 10-second map-start countdown holds the round

Gather_Queue_Kind :: enum u8 {
	Open,    // anyone signed in may join
	Clan,    // only members of the host's clan
	Friends, // only friends of the host (the first queued player)
}

Gather_Phase :: enum u8 {
	Idle,    // no match; the queue is open
	Accept,  // six are queued: 20 seconds for all six to accept, teams hidden
	Vote,    // one team is choosing the next map
	Playing, // a map is being played
	Between, // legacy: the old random decider transition; no longer sent
	Honour,  // the series is decided; players give honour and dishonour
	Results, // the stats screen after honour, before the queue reopens
}

// A side, or a map result: Draw is only a result.
Gather_Side :: enum u8 {
	None,
	Alpha,
	Bravo,
	Draw,
}

Gather_Action :: enum u8 {
	Join_Queue,
	Leave_Queue,
	Vote,
	Join_Deathmatch,
	Leave_Deathmatch,
	Honour,
	Dishonour,
	Honour_Ready,
	Join_Clan_Queue,
	Join_Friend_Queue,
	Start_Friend_Party,
	Party_Invite,
	Party_Accept,
	Party_Decline,
	Party_Leave,
	Accept_Gather,
	Decline_Gather,
}

// The fifteen maps this gather can be played on, sent on joining and when each gather
// draws its pool.
Msg_Gather_Pool :: struct {
	count: u8,
	maps:  [GATHER_POOL_MAX]Map_Name,
}

msg_gather_pool :: proc(b: ^Buffer, m: ^Msg_Gather_Pool) {
	net_u8(b, &m.count)
	if m.count > GATHER_POOL_MAX {
		b.bad = true
		return
	}
	for i in 0 ..< int(m.count) do net_string(b, &m.maps[i])
}

Gather_Roster_Entry :: struct {
	slot:    u8,
	team:    Gather_Side,
	name:    Name,
	mmr:     u16,
	captain: bool,
	voice:   bool, // sending voice frames right now
}

// Everything the client needs to draw the gather panel: the phase and timer, the series
// score, the maps played and coming, the vote (candidates, per-map counts, my vote) and
// the six players with their teams and MMR. `my_*` are this client's own.
Msg_Gather_State :: struct {
	phase:       Gather_Phase,
	match_id:    u32,
	queue_count: u8,
	queued:      bool,
	my_team:     Gather_Side,
	my_captain:  bool,
	alpha_wins:  u8,
	bravo_wins:  u8,
	drawn_maps:  u8,
	maps_played: u8,
	map_number:  u8, // 1 to 3: the map being played or coming
	map_names:   [3]Map_Name,
	map_results: [3]Gather_Side, // None until decided
	vote_team:   Gather_Side, // the team voting; on the map-3 all-six vote each player gets their own side
	vote_seconds: u16,
	my_vote:     u8, // 0 none, else the pool index plus one
	candidates:  u16, // bit i: map pool index i is still in this vote
	votes:       [GATHER_POOL_MAX]u8, // the voting team's votes, by pool index
	votes_alpha: [GATHER_POOL_MAX]u8, // all-six vote: Alpha's votes, by pool index
	votes_bravo: [GATHER_POOL_MAX]u8, // all-six vote: Bravo's votes, by pool index
	roster_count: u8,
	roster:      [GATHER_ROSTER_MAX]Gather_Roster_Entry,
	dm_joined:   bool,   // this player is in the waiting-room deathmatch
	dm_count:    u8,     // players currently in it
	dm_map:      Map_Name, // the map it is on, while the gather is idle
	honour_pick: u8,     // this player's chosen target slot, or GATHER_HONOUR_NONE
	dishonour_pick: u8,  // and this player's dishonour target, or GATHER_HONOUR_NONE
	honour_ready: bool,  // this player has finished choosing
	honour_ready_count: u8, // how many of the six have finished
	queue_kind: Gather_Queue_Kind, // the waiting queue's mode
	queue_host: Name,    // the first player in the queue, for a friend queue
	queue_clan: Clan_Name, // the clan, for a clan queue
	queue_eligible: bool, // this player may join the queue now
	can_clan_queue: bool, // this player is in a clan
	can_friend_queue: bool, // this player has at least one friend
	queue_names: [GATHER_ROSTER_MAX]Name, // the players in the queue, in order
	queue_accepts: [GATHER_ROSTER_MAX]bool, // whether each queued player accepted the current gather
	accept_ready: bool, // this player has accepted the gather
	accept_count: u8, // how many of the six have accepted
}

msg_gather_state :: proc(b: ^Buffer, m: ^Msg_Gather_State) {
	net_enum(b, &m.phase)
	net_u32(b, &m.match_id)
	net_u8(b, &m.queue_count)
	net_bool(b, &m.queued)
	net_enum(b, &m.my_team)
	net_bool(b, &m.my_captain)
	net_u8(b, &m.alpha_wins)
	net_u8(b, &m.bravo_wins)
	net_u8(b, &m.drawn_maps)
	net_u8(b, &m.maps_played)
	net_u8(b, &m.map_number)
	for &name in m.map_names do net_string(b, &name)
	for &result in m.map_results do net_enum(b, &result)
	net_enum(b, &m.vote_team)
	net_u16(b, &m.vote_seconds)
	net_u8(b, &m.my_vote)
	net_u16(b, &m.candidates)
	for &vote in m.votes do net_u8(b, &vote)
	for &vote in m.votes_alpha do net_u8(b, &vote)
	for &vote in m.votes_bravo do net_u8(b, &vote)
	net_u8(b, &m.roster_count)
	if m.roster_count > GATHER_ROSTER_MAX {
		b.bad = true
		return
	}
	for i in 0 ..< int(m.roster_count) {
		entry := &m.roster[i]
		net_u8(b, &entry.slot)
		net_enum(b, &entry.team)
		net_string(b, &entry.name)
		net_u16(b, &entry.mmr)
		net_bool(b, &entry.captain)
		net_bool(b, &entry.voice)
	}
	net_bool(b, &m.dm_joined)
	net_u8(b, &m.dm_count)
	net_string(b, &m.dm_map)
	net_u8(b, &m.honour_pick)
	net_u8(b, &m.dishonour_pick)
	net_bool(b, &m.honour_ready)
	net_u8(b, &m.honour_ready_count)
	net_enum(b, &m.queue_kind)
	net_string(b, &m.queue_host)
	net_string(b, &m.queue_clan)
	net_bool(b, &m.queue_eligible)
	net_bool(b, &m.can_clan_queue)
	net_bool(b, &m.can_friend_queue)
	for &name in m.queue_names do net_string(b, &name)
	for &accepted in m.queue_accepts do net_bool(b, &accepted)
	net_bool(b, &m.accept_ready)
	net_u8(b, &m.accept_count)
}

Msg_Gather_Action :: struct {
	action:    Gather_Action,
	map_index: u8, // for Vote: 0 to 9, the pool index
	target:    u8, // for Honour/Dishonour: a roster slot, or GATHER_HONOUR_NONE
}

msg_gather_action :: proc(b: ^Buffer, m: ^Msg_Gather_Action) {
	net_enum(b, &m.action)
	net_u8(b, &m.map_index)
	net_u8(b, &m.target)
}

// One player's totals for the whole gather, sent when the stats screen opens: every
// map's stats added up, and the honour and dishonour that player received.
Gather_Summary_Entry :: struct {
	slot:          u8,
	team:          Gather_Side,
	name:          Name,
	mmr:           u16,
	kills:         u32,
	deaths:        u32,
	assists:       u32,
	damage_dealt:  u32,
	damage_taken:  u32,
	captures:      u32,
	flag_grabs:    u32,
	flag_returns:  u32,
	flag_drops:    u32,
	flag_throws:   u32,
	headshots:     u32,
	shots_fired:   u32,
	shots_hit:     u32,
	honour:        u8,
	dishonour:     u8,
	rating:        u16, // soldat-stats-web score × 10, 0 when not rated
	rounds:        u8,  // counted maps in the series (averages divide by this)
}

Msg_Gather_Summary :: struct {
	count:    u8,
	players:  [GATHER_ROSTER_MAX]Gather_Summary_Entry,
	mvp_slot: u8, // the MVP's slot, or GATHER_MVP_NONE
}

msg_gather_summary :: proc(b: ^Buffer, m: ^Msg_Gather_Summary) {
	net_u8(b, &m.count)
	if m.count > GATHER_ROSTER_MAX {
		b.bad = true
		return
	}
	for i in 0 ..< int(m.count) {
		e := &m.players[i]
		net_u8(b, &e.slot)
		net_enum(b, &e.team)
		net_string(b, &e.name)
		net_u16(b, &e.mmr)
		net_u32(b, &e.kills)
		net_u32(b, &e.deaths)
		net_u32(b, &e.assists)
		net_u32(b, &e.damage_dealt)
		net_u32(b, &e.damage_taken)
		net_u32(b, &e.captures)
		net_u32(b, &e.flag_grabs)
		net_u32(b, &e.flag_returns)
		net_u32(b, &e.flag_drops)
		net_u32(b, &e.flag_throws)
		net_u32(b, &e.headshots)
		net_u32(b, &e.shots_fired)
		net_u32(b, &e.shots_hit)
		net_u8(b, &e.honour)
		net_u8(b, &e.dishonour)
		net_u16(b, &e.rating)
		net_u8(b, &e.rounds)
	}
	net_u8(b, &m.mvp_slot)
}

// The public lobby's handoff: the gather is starting on another server, and the client
// should reconnect there. Sent reliably to the six queued players.
Msg_Gather_Redirect :: struct {
	address: Gather_Address,
	note:    Text,
}

msg_gather_redirect :: proc(b: ^Buffer, m: ^Msg_Gather_Redirect) {
	net_string(b, &m.address)
	net_string(b, &m.note)
}

// A pause, by a player or an admin. The server sends this on every pause or unpause, and
// to a player joining while the game is paused. by_slot is PAUSE_NO_PLAYER for an admin
// pause, or PAUSE_MAP_START for the gather's map-start countdown; by_name is the player's
// name (empty for an admin or the map-start countdown).
Msg_Pause :: struct {
	paused:         bool,
	by_slot:        u8,
	by_name:        Name,
	resume_seconds: u8, // !up countdown before the round resumes; 0 when not resuming
	auto_resume_seconds: u8, // player's !p auto-unpause warning; 0 outside the last five seconds
}

msg_pause :: proc(b: ^Buffer, m: ^Msg_Pause) {
	net_bool(b, &m.paused)
	net_u8(b, &m.by_slot)
	net_string(b, &m.by_name)
	net_u8(b, &m.resume_seconds)
	net_u8(b, &m.auto_resume_seconds)
}

// ---------------------------------------------------------------------------------
// Waiting-room parties and queues

Gather_Party_Kind :: enum u8 {
	None,
	Friends, // up to 3 friends, kept together on one team in the public gather
	Clan,    // 3 clan members, matched against another clan
}

GATHER_PARTY_NONE :: 0xFF
GATHER_PARTY_MAX :: 3
GATHER_PARTY_CANDIDATES_MAX :: 8
GATHER_PARTY_INVITES_MAX :: 1

Gather_Party_Member :: struct {
	slot:   u8,
	name:   Name,
	leader: bool,
}

Gather_Party_Candidate :: struct {
	slot: u8,
	name: Name,
}

Gather_Party_Invite :: struct {
	leader_slot: u8,
	leader_name: Name,
	kind:        Gather_Party_Kind,
	clan:        Clan_Name,
}

// The party and queue state for one player: their own party (if any), the online
// friends/clan members the leader may invite, any invitation they have received, and
// whether a clan party is waiting in the clan queue.
Msg_Gather_Party :: struct {
	kind:           Gather_Party_Kind,
	leader_slot:    u8, // GATHER_PARTY_NONE when there is no party
	member_count:   u8,
	members:        [GATHER_PARTY_MAX]Gather_Party_Member,
	queued:         bool,
	candidate_count: u8,
	candidates:     [GATHER_PARTY_CANDIDATES_MAX]Gather_Party_Candidate,
	invite_count:   u8,
	invites:        [GATHER_PARTY_INVITES_MAX]Gather_Party_Invite,
	clan_waiting:   bool,
	waiting_clan:   Clan_Name,
	waiting_size:   u8,
}

msg_gather_party :: proc(b: ^Buffer, m: ^Msg_Gather_Party) {
	net_enum(b, &m.kind)
	net_u8(b, &m.leader_slot)
	net_u8(b, &m.member_count)
	if m.member_count > GATHER_PARTY_MAX {
		b.bad = true
		return
	}
	for i in 0 ..< int(m.member_count) {
		e := &m.members[i]
		net_u8(b, &e.slot)
		net_string(b, &e.name)
		net_bool(b, &e.leader)
	}
	net_bool(b, &m.queued)
	net_u8(b, &m.candidate_count)
	if m.candidate_count > GATHER_PARTY_CANDIDATES_MAX {
		b.bad = true
		return
	}
	for i in 0 ..< int(m.candidate_count) {
		e := &m.candidates[i]
		net_u8(b, &e.slot)
		net_string(b, &e.name)
	}
	net_u8(b, &m.invite_count)
	if m.invite_count > GATHER_PARTY_INVITES_MAX {
		b.bad = true
		return
	}
	for i in 0 ..< int(m.invite_count) {
		e := &m.invites[i]
		net_u8(b, &e.leader_slot)
		net_string(b, &e.leader_name)
		net_enum(b, &e.kind)
		net_string(b, &e.clan)
	}
	net_bool(b, &m.clan_waiting)
	net_string(b, &m.waiting_clan)
	net_u8(b, &m.waiting_size)
}

// ---------------------------------------------------------------------------------
// Voice: 16 kHz mono signed 16-bit PCM, 20 ms a frame (320 samples, 640 bytes).

VOICE_RATE :: 16000
VOICE_FRAME_SAMPLES :: 320
VOICE_FRAME_BYTES :: 640

Msg_Voice :: struct {
	slot: u8, // filled in by the server
	seq:  u16,
	data: [VOICE_FRAME_BYTES]u8,
}

msg_voice :: proc(b: ^Buffer, m: ^Msg_Voice) {
	net_u8(b, &m.slot)
	net_u16(b, &m.seq)
	for &byte in m.data do net_u8(b, &byte)
}

// A player's self-reported voice state, also used with `present` false to clear a slot.
Msg_Voice_Status :: struct {
	slot:       u8, // filled in by the server
	present:    bool,
	mic_muted:  bool,
	deafened:   bool,
}

msg_voice_status :: proc(b: ^Buffer, m: ^Msg_Voice_Status) {
	net_u8(b, &m.slot)
	net_bool(b, &m.present)
	net_bool(b, &m.mic_muted)
	net_bool(b, &m.deafened)
}

// ---------------------------------------------------------------------------------
// SSM: the waiting-room Super Soldat Mates free-for-all fighting minigame.

SSM_QUEUE_MAX :: 8
SSM_PROJECTILES_MAX :: 4
SSM_MAX_FIGHTERS :: 6
SSM_DROPS_MAX :: 8
SSM_KIT_DROPS_MAX :: 4
SSM_BULLETS_MAX :: 24
SSM_SFX_MAX :: 16
SSM_NO_SLOT :: 0xFF
SSM_FIGHTER_COUNT :: 4

// Fight Game active kit flags (Fighter_Frame.kits).
SSM_KIT_BERSERK :: u8(1 << 0)
SSM_KIT_VEST :: u8(1 << 1)
SSM_KIT_PREDATOR :: u8(1 << 2)

SSM_Fighter :: enum u8 {
	Ryu,
	Ken,
	Blanka,
	Dhalsim,
}

SSM_Phase :: enum u8 {
	Inactive,
	Waiting,    // no fight yet: a champion waits and/or challengers queue
	Countdown,  // the next round is about to begin
	Fighting,
	Round_End,  // the round is decided; the next is about to begin
	Match_End,  // the match is decided; the result stands before the next challenger
}

SSM_Fighter_State :: enum u8 {
	Idle,
	Walk,
	Jump,
	Crouch,
	Attack,
	Block,
	Hit,
	KO,
	Roll,   // a Soldat roll: crouch while moving on the ground
	Cannon, // legacy, unused: the normal Soldat movement has no cannonball state
	Prone,  // lying down; with the jet held, the superman glide
}

SSM_Attack :: enum u8 {
	None,
	Light,
	Heavy,
	Kick,
	Special,
	Secondary, // the fighter's second power, on a cooldown
}

// The selectable powers. Offline training and online SSM both mix these independently:
// the chosen primary special and secondary power define the fighter.
SSM_Primary_Power :: enum u8 {
	Hadouken,
	Shoryuken,
	Electric_Thunder,
	Yoga_Fire,
}

SSM_PRIMARY_COUNT :: 4

SSM_Secondary_Power :: enum u8 {
	Shoryuken,
	Hadouken,
	Rolling_Attack,
	Yoga_Flame,
}

SSM_SECONDARY_COUNT :: 4

SSM_Action_Kind :: enum u8 {
	Join,
	Leave,
	Select_Fighter,
	Practice, // toggle solo practice against the Training Dummy
}

SSM_Player :: struct {
	slot:    u8, // SSM_NO_SLOT when empty
	fighter: SSM_Fighter, // legacy gostek archetype, derived from the primary power
	name:    Name,
	primary_power:   SSM_Primary_Power,
	secondary_power: SSM_Secondary_Power,
}

Msg_SSM_Action :: struct {
	action:  SSM_Action_Kind,
	fighter: SSM_Fighter, // legacy gostek archetype, derived from primary_power
	primary_power:   SSM_Primary_Power, // the chosen primary special
	secondary_power: SSM_Secondary_Power, // the chosen secondary power
}

msg_ssm_action :: proc(b: ^Buffer, m: ^Msg_SSM_Action) {
	net_enum(b, &m.action)
	net_enum(b, &m.fighter)
	net_enum(b, &m.primary_power)
	net_enum(b, &m.secondary_power)
}

// The queue, champion, current match, round score and last result. Sent reliably
// whenever any of it changes, and to a player joining while SSM is running.
Msg_SSM_State :: struct {
	active:           bool,
	phase:            SSM_Phase,
	practice:         bool, // solo practice against the Training Dummy
	map_name:         Map_Name, // the real Soldat map chosen for this match/practice
	round:            u8, // current/next round, 1..3
	queue_count:      u8,
	queue:            [SSM_QUEUE_MAX]SSM_Player,
	roster_count:     u8, // fighters in the current match/lobby, 0..6 (includes champion/challenger)
	roster:           [SSM_MAX_FIGHTERS]SSM_Player,
	roster_looks:     [SSM_MAX_FIGHTERS]game.Look, // each roster fighter's selected gostek
	champion:         SSM_Player,
	challenger:       SSM_Player,
	champion_rounds:  u8,
	challenger_rounds: u8,
	winner_slot:      u8, // last match's winner, SSM_NO_SLOT when none
	winner_name:      Name,
	winner_fighter:   SSM_Fighter,
	loser_name:       Name,
	loser_fighter:    SSM_Fighter,
	winner_mmr:       u32,
	loser_mmr:        u32,
	winner_gain:      i32,
}

msg_ssm_player :: proc(b: ^Buffer, m: ^SSM_Player) {
	net_u8(b, &m.slot)
	net_enum(b, &m.fighter)
	net_string(b, &m.name)
	net_enum(b, &m.primary_power)
	net_enum(b, &m.secondary_power)
}

msg_ssm_state :: proc(b: ^Buffer, m: ^Msg_SSM_State) {
	net_bool(b, &m.active)
	net_enum(b, &m.phase)
	net_bool(b, &m.practice)
	net_string(b, &m.map_name)
	net_u8(b, &m.round)
	net_u8(b, &m.queue_count)
	if m.queue_count > SSM_QUEUE_MAX {
		b.bad = true
		return
	}
	for i in 0 ..< int(m.queue_count) do msg_ssm_player(b, &m.queue[i])
	net_u8(b, &m.roster_count)
	if m.roster_count > SSM_MAX_FIGHTERS {
		b.bad = true
		return
	}
	for i in 0 ..< int(m.roster_count) do msg_ssm_player(b, &m.roster[i])
	for i in 0 ..< int(m.roster_count) do fields_serialize(b, LOOK_FIELDS, &m.roster_looks[i], nil)
	msg_ssm_player(b, &m.champion)
	msg_ssm_player(b, &m.challenger)
	net_u8(b, &m.champion_rounds)
	net_u8(b, &m.challenger_rounds)
	net_u8(b, &m.winner_slot)
	net_string(b, &m.winner_name)
	net_enum(b, &m.winner_fighter)
	net_string(b, &m.loser_name)
	net_enum(b, &m.loser_fighter)
	net_u32(b, &m.winner_mmr)
	net_u32(b, &m.loser_mmr)
	net_signed(b, &m.winner_gain, 16)
}

SSM_Fighter_Frame :: struct {
	active:      bool,
	slot:        u8,
	lives:       u8, // stocks left (0 when eliminated)
	points:      i32, // this round's score
	shield:      bool, // the damage-blocking shield is up (0.5s, or 5s on respawn)
	parachute:   bool, // falling from the respawn sky under a parachute
	character:   SSM_Fighter,
	x, y:        f32, // world coordinates on the chosen Soldat map
	facing_left: bool,
	health:      u16,
	state:       SSM_Fighter_State,
	attack:      SSM_Attack,
	timer:       u16, // attack / state ticks gone or left; the client only animates
	hitstun:     u16,
	blocking:    bool,
	combo:       u8,
	secondary_cd: u16, // ticks until the secondary power is ready; 0 ready
	jetting:     bool, // the jet is firing this tick (flames)
	fuel:        u8,   // jet fuel left, 0..100
	legs:        u8,   // Soldat legs animation id (resources.Animation_Id)
	legs_frame:  u8,   // its 1-based frame
	body:        u8,   // Soldat body animation id
	body_frame:  u8,   // its 1-based frame
	primary_power:   SSM_Primary_Power,
	secondary_power: SSM_Secondary_Power,
	weapon:          res.Weapon, // the weapon in hand (Punch when empty)
	ammo:            u16, // charges/bullets left in it
	kits:            u8, // active kit flags (SSM_KIT_*)
	aim_x, aim_y:    f32, // unit aim direction
	death_health:    i32, // health at death (negative: Soldat's gore tiers)
	death_part:      u8,  // pose point last hit, for the corpse's cuts
	death_vx, death_vy: f32, // body velocity at death, for the ragdoll's fling
}

SSM_Projectile_Frame :: struct {
	active: bool,
	owner:  u8, // fighter index, 0 or 1
	x, y:   f32,
	kind:   u8, // character / special flavour, for the client's colour and shape
}

// A weapon lying on the ground in the Fight Game.
SSM_Drop_Frame :: struct {
	active: bool,
	weapon: res.Weapon,
	x, y:   f32,
	flip:   bool,
	angle:  f32, // the long axis's angle, for the tumbling gun's drawn orientation
}

// A Berserk or Predator kit falling or lying on the stage (Vest is reserved).
SSM_Kit_Frame :: struct {
	active: bool,
	kind:   game.Fight_Kit_Kind,
	x, y:   f32,
}

// A bullet in flight (or a stuck shuriken), enough to draw it with the core art.
SSM_Bullet_Frame :: struct {
	active: bool,
	owner:  u8,
	weapon: res.Weapon,
	x, y:   f32,
	vx, vy: f32,
	timeout: u16,
	stuck:  bool,
}

// A Fight Game sound cue for the client's Soldat sound bank (shots, hits, deaths,
// explosions, wall knocks, pickups and respawns). Positions are in map space.
SSM_Sfx_Kind :: enum u8 {
	None,
	Fire,
	Hit,
	Shield,
	Death,
	Explosion,
	Wall,
	Pickup,
	Spawn,
	Lightsaber_Hit,
	Double_Kill,
	Triple_Kill,
	Multi_Kill,
	Deflect,
	Kill,
	Blood, // a hit's blood burst; no sound of its own
}

SSM_Sfx :: struct {
	kind:   SSM_Sfx_Kind,
	weapon: res.Weapon,
	owner:  u8, // fighter the cue belongs to (SSM_NO_SLOT when none)
	victim: u8, // Kill: the fighter killed (SSM_NO_SLOT when none)
	x, y:   f32,
}

Msg_SSM_Frame :: struct {
	phase:       SSM_Phase,
	round:       u8,
	timer_ticks: u16, // round clock, or the phase's countdown
	fighters:    [SSM_MAX_FIGHTERS]SSM_Fighter_Frame,
	projectiles: [SSM_PROJECTILES_MAX]SSM_Projectile_Frame,
	drops:       [SSM_DROPS_MAX]SSM_Drop_Frame,
	kits:        [SSM_KIT_DROPS_MAX]SSM_Kit_Frame,
	bullets:     [SSM_BULLETS_MAX]SSM_Bullet_Frame,
	sfx_serial:  u32,
	sfx_count:   u8,
	sfx:         [SSM_SFX_MAX]SSM_Sfx,
}

msg_ssm_frame :: proc(b: ^Buffer, m: ^Msg_SSM_Frame) {
	net_enum(b, &m.phase)
	net_u8(b, &m.round)
	net_u16(b, &m.timer_ticks)
	for &f in m.fighters {
		net_bool(b, &f.active)
		net_u8(b, &f.slot)
		net_u8(b, &f.lives)
		net_signed(b, &f.points, 32)
		net_bool(b, &f.shield)
		net_bool(b, &f.parachute)
		net_enum(b, &f.character)
		net_f32(b, &f.x)
		net_f32(b, &f.y)
		net_bool(b, &f.facing_left)
		net_u16(b, &f.health)
		net_enum(b, &f.state)
		net_enum(b, &f.attack)
		net_u16(b, &f.timer)
		net_u16(b, &f.hitstun)
		net_bool(b, &f.blocking)
		net_u8(b, &f.combo)
		net_u16(b, &f.secondary_cd)
		net_bool(b, &f.jetting)
		net_u8(b, &f.fuel)
		net_u8(b, &f.legs)
		net_u8(b, &f.legs_frame)
		net_u8(b, &f.body)
		net_u8(b, &f.body_frame)
		net_enum(b, &f.primary_power)
		net_enum(b, &f.secondary_power)
		net_enum(b, &f.weapon)
		net_u16(b, &f.ammo)
		net_u8(b, &f.kits)
		net_f32(b, &f.aim_x)
		net_f32(b, &f.aim_y)
		net_signed(b, &f.death_health, 32)
		net_u8(b, &f.death_part)
		net_f32(b, &f.death_vx)
		net_f32(b, &f.death_vy)
	}
	for &p in m.projectiles {
		net_bool(b, &p.active)
		net_u8(b, &p.owner)
		net_f32(b, &p.x)
		net_f32(b, &p.y)
		net_u8(b, &p.kind)
	}
	for &d in m.drops {
		net_bool(b, &d.active)
		net_enum(b, &d.weapon)
		net_f32(b, &d.x)
		net_f32(b, &d.y)
		net_bool(b, &d.flip)
		net_f32(b, &d.angle)
	}
	for &k in m.kits {
		net_bool(b, &k.active)
		net_enum(b, &k.kind)
		net_f32(b, &k.x)
		net_f32(b, &k.y)
	}
	for &bl in m.bullets {
		net_bool(b, &bl.active)
		net_u8(b, &bl.owner)
		net_enum(b, &bl.weapon)
		net_f32(b, &bl.x)
		net_f32(b, &bl.y)
		net_f32(b, &bl.vx)
		net_f32(b, &bl.vy)
		net_u16(b, &bl.timeout)
		net_bool(b, &bl.stuck)
	}
	net_u32(b, &m.sfx_serial)
	net_u8(b, &m.sfx_count)
	for &e in m.sfx {
		net_enum(b, &e.kind)
		net_enum(b, &e.weapon)
		net_u8(b, &e.owner)
		net_u8(b, &e.victim)
		net_f32(b, &e.x)
		net_f32(b, &e.y)
	}
}

SSM_INPUT_LEFT :: u8(1 << 0)
SSM_INPUT_RIGHT :: u8(1 << 1)
SSM_INPUT_UP :: u8(1 << 2)
SSM_INPUT_DOWN :: u8(1 << 3)
SSM_INPUT_LIGHT :: u8(1 << 4)
SSM_INPUT_HEAVY :: u8(1 << 5)
SSM_INPUT_BLOCK :: u8(1 << 6)
SSM_INPUT_SECONDARY :: u8(1 << 7)
// Aim bits in Msg_SSM_Input.dir (the high bits; movement uses the low four). Exactly one
// set overrides the automatic facing that way; neither or both keep facing the opponent.
SSM_INPUT_AIM_LEFT :: u8(1 << 4)
SSM_INPUT_AIM_RIGHT :: u8(1 << 5)
// Extra bits in Msg_SSM_Input.extra. The jet is held to fly on the real fuel tank; prone
// is a fresh press that toggles lying down.
SSM_INPUT_JET :: u8(1 << 0)
SSM_INPUT_PRONE :: u8(1 << 1)
SSM_INPUT_KICK :: u8(1 << 2)
SSM_INPUT_CHANGE :: u8(1 << 3) // fresh press: switch primary/secondary weapon
SSM_INPUT_RELOAD :: u8(1 << 4) // fresh press: reload / charge the weapon

Msg_SSM_Input :: struct {
	dir:     u8, // left/right/up/down bits, plus the aim-left/aim-right bits
	buttons: u8, // light/secondary held = Fire; heavy = throw/drop (knife, shuriken)
	extra:   u8, // jet/prone/change/reload bits (SSM_INPUT_*)
	aim_x:   f32, // unit aim direction from the client's cursor; zero = auto-face nearest
	aim_y:   f32,
}

msg_ssm_input :: proc(b: ^Buffer, m: ^Msg_SSM_Input) {
	net_u8(b, &m.dir)
	net_u8(b, &m.buttons)
	net_u8(b, &m.extra)
	net_f32(b, &m.aim_x)
	net_f32(b, &m.aim_y)
}

// ---------------------------------------------------------------------------------
// The game's ids on the wire

net_slot :: proc(b: ^Buffer, v: ^game.Soldier_Id) {
	x := u32(v^)
	net_range(b, &x, game.MAX_PLAYERS - 1)
	v^ = game.Soldier_Id(x)
}

// A slot, or none: 0 for none, else the slot and one.
net_maybe_slot :: proc(b: ^Buffer, v: ^Maybe(game.Soldier_Id)) {
	x := u32(v.? or_else 0) + 1 if v^ != nil else 0
	net_range(b, &x, game.MAX_PLAYERS)
	v^ = game.Soldier_Id(x - 1) if x != 0 else nil
}
