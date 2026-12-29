package server

import sa "core:container/small_array"
import "core:fmt"
import "core:log"
import "core:strings"
import "core:time"

import "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"

// Gathers: one 3v3 best-of-three at a time on a server started with -gather. The server
// still hosts the game (server.odin); this file is the queue, the MMR-balanced teams,
// the one-minute map votes, and every match, map and player stat written to the SQLite
// database the platform also serves.
// While the gather is idle, signed-in players can opt into a teamless five-minute
// deathmatch (Rok, Jungle, Arena, Arena2, Arena3) without leaving the queue; it is
// recorded in its own tables for the deathmatch ranking and interrupted when a gather
// forms.
//
//   Idle -> Accept -> Vote (Alpha, map 1) -> Playing -> Vote (Bravo, map 2) -> Playing
//        -> 2-0: Honour; else Vote (all six, map 3) -> Playing map 3 -> Honour
//   Honour (45 s, all six ready ends it early) -> Results (30 s stats) -> Idle
//
// A full queue opens a 20-second accept window for all six players; the match is locked
// only once they all accept. That applies to the public queue, friend parties, a
// standalone gather server and the clan 3v3. A disconnect keeps the seat, team and stats
// for that account to reconnect; the match continues without them. Only a majority of
// each team's !cancel aborts a running gather; the queue reopens after the stats screen
// or an abort.

GATHER_QUEUE_SIZE :: 6
GATHER_TEAM_SIZE :: GATHER_QUEUE_SIZE / 2
GATHER_CANCEL_VOTES :: GATHER_TEAM_SIZE / 2 + 1 // a majority of each three-player team
GATHER_PICK_SECONDS :: 60
GATHER_ACCEPT_SECONDS :: 20 // the six queued players accept before a gather starts
GATHER_ACCEPT_COOLDOWN_SECONDS :: 30 // after letting the accept window time out, before queueing again
GATHER_MAP_START_SECONDS :: 10 // ready-up hold before a gather map starts playing
GATHER_HONOUR_SECONDS :: 15
GATHER_STATS_SECONDS :: 15
GATHER_DM_POOL_MAX :: 5
GATHER_ASSIST_TICKS :: 5 * game.TICK_RATE // a teammate's damage counts for an assist this long
GATHER_ASSIST_DAMAGE_FRACTION :: f32(0.25) // at least 25% of a full life dealt for an assist
GATHER_EVENT_MAX :: 1024
GATHER_HEAD_PART :: 12 // Hit.part for the head (skeleton labels are stored 1-based)

// Every competitive CTF map, by the .pms stem under data/maps. Each gather draws a
// 15-map pool: the ten fixed maps below plus five random maps from the rest (10 + 5 = 15).
@(rodata)
GATHER_FIXED_MAPS := [10]string {
	"ctf_Guardian", "ctf_Rotten", "ctf_IceBeam", "ctf_Wretch", "ctf_newLava",
	"ctf_Mint", "ctf_Pod", "ctf_Spark", "ctf_Campeche", "ctf_Blade",
}

@(rodata)
GATHER_ALL_MAPS := [45]string {
	"ctf_Aftermath", "ctf_Amnesia", "ctf_Arabic", "ctf_Ash", "ctf_B2b", "ctf_Blade",
	"ctf_Bolanos", "ctf_Campeche", "ctf_Catadon", "ctf_Chispas", "ctf_Cobra", "ctf_Death",
	"ctf_Division", "ctf_Dropdown", "ctf_Fl", "ctf_Flash", "ctf_Guardian",
	"ctf_Hormone", "ctf_IceBeam", "ctf_Mint", "ctf_newLaos", "ctf_newLava",
	"ctf_newLavaNB", "ctf_Nuubia", "ctf_oldLava", "ctf_Omen", "ctf_Paradigm",
	"ctf_Pod", "ctf_Razer", "ctf_redshep", "ctf_Rift", "ctf_Rotten", "ctf_Run", "ctf_Scorpion",
	"ctf_Snakebite", "ctf_Spark", "ctf_Steel", "ctf_Triumph", "ctf_Tv", "ctf_Tyrus",
	"ctf_Viet", "ctf_Voland", "ctf_Wretch", "ctf_WretchNB", "ctf_X",
}

GATHER_ALL_MAPS_MAX :: 64
GATHER_FIXED_MAP_COUNT :: 10
GATHER_RANDOM_MAP_COUNT :: 5 // 10 fixed + 5 random = the 15 selectable maps

// The deathmatch pool, random each map: only the teamless deathmatch maps, never a CTF
// map. The public lobby and every gather worker draw their deathmatch rounds from these.
@(rodata)
GATHER_DM_MAP_POOL := [GATHER_DM_POOL_MAX]string {
	"Rok",
	"Jungle",
	"Arena",
	"Arena2",
	"Arena3",
}

Gather_Map_Stats :: struct {
	kills:        i64,
	deaths:       i64,
	assists:      i64,
	damage_dealt: f64,
	damage_taken: f64,
	captures:     i64,
	grabs:        i64,
	returns:      i64,
	drops:        i64,
	throws:       i64,
	headshots:    i64,
	shots_fired:  i64,
	shots_hit:    i64,
	clean_caps:   i64,
	carrier_kills: i64,
	covering_kills: i64,
	return_value: f64,
	// Flag-carry time in ticks (stored as whole seconds in player_map_stats).
	flag_carry_ticks: i64,
}

// Per-weapon stats for one player in the current map/round. The weapon name stored in
// the database is WEAPON_STAT_NAMES, so the website can group by it directly.
Weapon_Use_Stats :: struct {
	shots_fired:  i64,
	shots_hit:    i64,
	damage_dealt: f64,
	kills:        i64,
	headshots:    i64,
}

Map_Event_Kind :: enum u8 {
	Kill,
	Death,
	Capture,
	Grab,
	Return,
}

Map_Event :: struct {
	account_id: i64,
	kind:       Map_Event_Kind,
	pos:        utils.Vec2,
}

// One account's deathmatch waiting-room stats for the map being played. Kept by account
// rather than by slot, so a player who leaves or is replaced still gets the round's
// numbers saved.
Gather_DM_Player :: struct {
	account_id:   i64,
	name:         net.Name,
	kills:        i64,
	deaths:       i64,
	damage_dealt: f64,
	damage_taken: f64,
	headshots:    i64,
	shots_fired:  i64,
	shots_hit:    i64,
	weapons:      [res.Weapon]Weapon_Use_Stats,
}

Gather :: struct {
	enabled:        bool,
	stats_enabled:  bool, // public server account/stats DB, without the gather queue
	lobby:          bool, // public deathmatch lobby: queue here, redirect the six to a worker
	ssm_only:       bool, // dedicated Super Soldat Mates server: no gather queue; SSM is the whole server
	waiting_games:  bool, // legacy in-gather waiting deathmatch/SSM; tests and the old -lobby handoff only
	worker:         bool, // dedicated gather match server awaiting/playing the lobby's assignment
	worker_address: string, // this worker's public host:port
	lobby_address:  string, // where this worker sends its players back after a match
	db:             Gather_DB,
	social_last_id: i64, // last social_messages id delivered; starts at the max id when the DB opens
	phase:          net.Gather_Phase,
	active:         bool, // a match is locked: queue closed until Results ends
	match_id:       i64,
	match_started:  i64,
	queue:          [GATHER_QUEUE_SIZE]game.Soldier_Id,
	queue_count:    int,
	queue_kind:     net.Gather_Queue_Kind, // Open, Clan (same clan) or Friends (the host's friends)
	queue_clan:     net.Clan_Name,         // the clan of a clan queue's host; empty otherwise
	queue_clan_id:  i64,                   // its id, for checking who may join
	// Waiting-room parties: one active party per leader slot, the leader a member belongs
	// to (nil when none), and the pending invite a target slot has received (at most one).
	parties:        [MAX_PLAYERS]Gather_Party_State,
	party_of:       [MAX_PLAYERS]Maybe(game.Soldier_Id),
	invites:        [MAX_PLAYERS]Gather_Party_Invite_State,
	ssm:           SSM, // the waiting room's Super Soldat Mates free-for-all (ssm.odin)
	all_maps:       [GATHER_ALL_MAPS_MAX]net.Map_Name,
	all_map_count:  int,
	maps:           [net.GATHER_POOL_MAX]net.Map_Name,
	map_count:      int,
	dm_maps:        [GATHER_DM_POOL_MAX]net.Map_Name,
	dm_map_count:   int,
	dm_players:     [MAX_PLAYERS]Gather_DM_Player,
	dm_player_count: int,
	dm_started_at:  i64,
	dm_recorded:    bool,
	series_accounts: [MAX_PLAYERS]i64,
	series_names:    [MAX_PLAYERS]net.Name,
	series_teams:    [MAX_PLAYERS]net.Gather_Side,
	series_mmr:      [MAX_PLAYERS]i32,
	series_stats:    [MAX_PLAYERS]Gather_Map_Stats,
	series_rating:   [MAX_PLAYERS]f64,
	rating_ready:    bool,
	honour_pick:     [MAX_PLAYERS]u8,
	dishonour_pick:  [MAX_PLAYERS]u8,
	honour_ready:    [MAX_PLAYERS]bool,
	honour_received: [MAX_PLAYERS]u8,
	dishonour_received: [MAX_PLAYERS]u8,
	map_number:     int, // the map being played, 0 before the first
	picking_map:    int, // the map the open vote is choosing
	map_names:      [3]net.Map_Name,
	map_results:    [3]net.Gather_Side,
	map_picks:      [3]net.Gather_Side, // the team that picked it, None for the all-six map-3 vote
	map_decider:    [3]bool,
	maps_played:    int,
	alpha_wins:     int,
	bravo_wins:     int,
	drawn_maps:     int,
	vote_team:      net.Gather_Side,
	vote_all:       bool, // map 3: all six players vote, not one team
	vote_deadline:  u32,
	vote_candidates: u16,
	votes:          [MAX_PLAYERS]u8, // pool index plus one; 0 for no vote
	cancel_votes:   [MAX_PLAYERS]bool, // !cancel votes, by roster slot, for this gather
	ff_votes:       [MAX_PLAYERS]bool, // !ff votes: all three of a team surrender the gather
	ffr_votes:      [MAX_PLAYERS]bool, // !ffr votes: all three of a team surrender this map
	map_started:    u32,
	map_start_hold: bool, // the 10-second pre-map countdown holds the round paused
	map_start_deadline: u32, // sv.ticks when the map-start hold ends
	deadline:       u32,
	stats:          [MAX_PLAYERS]Gather_Map_Stats,
	weapon_stats:   [MAX_PLAYERS][res.Weapon]Weapon_Use_Stats,
	// Per victim (first index), per attacker (second): the attacker's last damage to the
	// victim in this map, packed as (tick << 32) | sequence so later rulings in the same
	// tick count as more recent; 0 for none. Cleared on the victim's death.
	recent_damage:  [MAX_PLAYERS][MAX_PLAYERS]u64,
	damage_seq:     u32, // last sequence given to recorded damage; reset each map
	recent_damage_amount: [MAX_PLAYERS][MAX_PLAYERS]f32, // this life's effective damage to an enemy, by attacker
	// The scoring state for the soldat-stats-web rating: which flag is still a clean-carry
	// candidate and whose hands have touched it, which soldiers dropped a flag this tick,
	// and covering kills waiting for their flag run to end in a capture.
	flag_clean_valid: [game.MAX_THINGS]bool,
	flag_clean_owner: [game.MAX_THINGS]Maybe(game.Soldier_Id),
	flag_drop_tick:   [MAX_PLAYERS]bool,
	cover_pending:    [MAX_PLAYERS]i64,
	map_events:     [GATHER_EVENT_MAX]Map_Event,
	map_event_count: int,
	roster:         [net.GATHER_ROSTER_MAX]game.Soldier_Id,
	roster_count:   int,
	mmr_before:     [MAX_PLAYERS]i32,
	final_winner:   net.Gather_Side,
	rng:            game.Rng,
	dirty:          bool,
	last_second:    int,
	last_phase:     net.Gather_Phase,
	// The public lobby's assignment to one worker, or the worker's copy of it. The six
	// account ids are in roster order (Alpha's three first), with captain bits for
	// assignment_captain_mask. assignment_id 0: none.
	assignment_id:   i64,
	assignment_accounts: [GATHER_QUEUE_SIZE]i64,
	assignment_captain_mask: u32,
	assignment_expires_at: i64,
	worker_seen_at: i64,
	lobby_retry_at: i64,
	lobby_wait_told: bool,
	lobby_redirecting: [MAX_PLAYERS]bool,
	// Public queue snapshots for the Discord queue-status webhook (apps/server/discord.odin).
	discord_queue_ids: [GATHER_QUEUE_SIZE]i64,
	discord_queue_count: int,
	// The public queue's 20-second accept window, before the six are sent to a worker.
	accept_deadline: u32,
	accept_done: [MAX_PLAYERS]bool,
	// Who let the accept window time out, by account, and until when they may queue
	// again (server ticks). Kept apart from the player slot so reconnecting doesn't
	// escape the cooldown.
	accept_cooldowns: [MAX_PLAYERS]Accept_Cooldown,
}

Accept_Cooldown :: struct {
	account_id: i64,
	until:      u32,
}

// The gather's game rules: 10 minutes, 10 captures, respawns 3 to 5 seconds, one
// grenade at spawn, every gun available (the WM-v4 table the server was started with).
gather_tune_settings :: proc(settings: ^game.Game_Settings) {
	settings.mode = .CTF
	settings.time_limit = 10 * 60 * game.TICK_RATE
	settings.capture_limit = 10
	settings.respawn_min_wave = 3 * game.TICK_RATE
	settings.respawn_max_wave = 5 * game.TICK_RATE
	settings.max_grenades = 2 // the game's own 2 gives the 1 a soldier carries at spawn
	settings.medikit_cooldown = 2
	settings.rope = true // gather rounds allow the rope/boots row in the weapon menu
	settings.downroll = true // gathers allow the glide roll; the client's own Keybinds option still opts in
	settings.guns_off = {}
}

gather_init :: proc(sv: ^Server) -> bool {
	g := &sv.gather
	g.enabled = true
	g.ssm_only = sv.options.ssm
	g.waiting_games = sv.options.waiting_games && !g.ssm_only
	g.last_second = -1
	g.last_phase = .Idle
	g.rng = {(u64(time.now()._nsec) ~ 0x9E3779B97F4A7C15) | 1}
	path := sv.options.gather_db
	if path == "" do path = "gather.db"
	db, ok := gather_db_open(path)
	if !ok {
		g.enabled = false
		return false
	}
	g.db = db
	gather_parties_reset(g) // no parties before the first player joins
	ssm_reset(sv)          // SSM is inactive until someone joins it
	// Multiple gather servers can share this database. Do not mark other servers' live
	// matches aborted here; a crashed server's row is excluded by its 'live' status.
	// Don't replay the social chat that came before this server started: the poll begins
	// after the newest row already in the table.
	if last_id, id_ok := social_max_id(&g.db); id_ok {
		g.social_last_id = last_id
	} else {
		log.error("gather: the social chat cursor couldn't be read")
	}
	for name in GATHER_ALL_MAPS {
		file, found := map_file_name(sv, name)
		if !found {
			log.errorf("gather: the map pool's %s isn't in %s/maps", name, sv.options.data_dir)
			gather_db_close(&g.db)
			g.enabled = false
			return false
		}
		if g.all_map_count < GATHER_ALL_MAPS_MAX {
			utils.short_string_set(&g.all_maps[g.all_map_count], file)
			g.all_map_count += 1
		}
	}
	if !gather_choose_map_pool(g) {
		log.error("gather: the 15-map vote pool couldn't be made")
		gather_db_close(&g.db)
		g.enabled = false
		return false
	}
	for name in GATHER_DM_MAP_POOL {
		file, found := map_file_name(sv, name)
		if !found {
			log.errorf("gather: the deathmatch pool's %s isn't in %s/maps", name, sv.options.data_dir)
			gather_db_close(&g.db)
			g.enabled = false
			return false
		}
		utils.short_string_set(&g.dm_maps[g.dm_map_count], file)
		g.dm_map_count += 1
	}
	if !gather_start_idle_round(sv) {
		gather_db_close(&g.db)
		g.enabled = false
		return false
	}
	if g.ssm_only {
		log.infof("Super Soldat Mates server: account database %s", g.db.path)
	} else {
		log.infof("gather: hosting one 3v3 at a time, account database %s, %d maps (%d selectable per gather), %d deathmatch maps", g.db.path, g.all_map_count, g.map_count, g.dm_map_count)
	}
	return true
}

// The ten fixed maps are always in a gather's vote pool; five more are drawn from all
// other installed maps. The selected pool is stored in g.maps and sent to clients.
@(private = "file")
gather_choose_map_pool :: proc(g: ^Gather) -> bool {
	g.maps = {}
	g.map_count = 0
	fixed: [GATHER_FIXED_MAP_COUNT]net.Map_Name
	fixed_n := 0
	for name in GATHER_FIXED_MAPS {
		for i in 0 ..< g.all_map_count {
			if utils.short_string_text(&g.all_maps[i]) == name {
				fixed[fixed_n] = g.all_maps[i]
				fixed_n += 1
				break
			}
		}
	}
	if fixed_n != GATHER_FIXED_MAP_COUNT do return false
	for name in fixed {
		g.maps[g.map_count] = name
		g.map_count += 1
	}
	choices: [GATHER_ALL_MAPS_MAX]int
	choice_count := 0
	for i in 0 ..< g.all_map_count {
		name := utils.short_string_text(&g.all_maps[i])
		is_fixed := false
		for f in GATHER_FIXED_MAPS do if name == f do is_fixed = true
		if !is_fixed {
			choices[choice_count] = i
			choice_count += 1
		}
	}
	picks := min(GATHER_RANDOM_MAP_COUNT, choice_count)
	for _ in 0 ..< picks {
		at := game.rng_below(&g.rng, choice_count)
		g.maps[g.map_count] = g.all_maps[choices[at]]
		g.map_count += 1
		for j in at ..< choice_count - 1 do choices[j] = choices[j + 1]
		choice_count -= 1
	}
	return g.map_count == net.GATHER_POOL_MAX
}

gather_destroy :: proc(sv: ^Server) {
	g := &sv.gather
	if !g.enabled && !g.stats_enabled do return
	if g.worker && g.db.conn != nil {
		if g.assignment_id != 0 do lobby_set_assignment_state(g, g.assignment_id, "cancelled")
		g.assignment_id = 0
		lobby_set_worker_offline(g)
	}
	if g.enabled {
		if g.active && g.db.conn != nil {
			if g.phase == .Vote || g.phase == .Playing || g.phase == .Between {
				gather_db_set_aborted(g, "server stopped")
			}
		}
		if !g.active && g.phase == .Idle && g.dm_player_count > 0 && !g.dm_recorded && g.db.conn != nil {
			if !gather_dm_finalize(sv, "server") do log.error("gather: the deathmatch waiting-room map couldn't be saved on shutdown")
		}
	} else if g.stats_enabled && g.dm_player_count > 0 && !g.dm_recorded && g.db.conn != nil {
		if !gather_dm_finalize(sv, "server") do log.error("public stats: the deathmatch round couldn't be saved on shutdown")
	}
	if g.db.conn != nil do gather_db_close(&g.db)
	g.enabled = false
	g.stats_enabled = false
}

// A public deathmatch server's account/stats database, without the gather queue.
gather_stats_init :: proc(sv: ^Server) -> bool {
	g := &sv.gather
	path := sv.options.gather_db
	if path == "" do path = "gather.db"
	db, ok := gather_db_open(path)
	if !ok do return false
	g.db = db
	g.stats_enabled = true
	g.last_second = -1
	g.rng = {(u64(time.now()._nsec) ~ 0x9E3779B97F4A7C15) | 1}
	log.infof("public stats: account database %s", g.db.path)
	return true
}

// The account a session token names, if any. Used by the Hello check.
gather_authenticate :: proc(sv: ^Server, token: string, account: ^Gather_Account) -> bool {
	found, ok := gather_db_authenticate(&sv.gather.db, token)
	if ok do account^ = found
	return ok
}

// Whether the gather is deciding rounds and maps right now, so the usual automatic
// rotation stays out of its way.
gather_round_held :: proc(sv: ^Server) -> bool {
	// A gather owns every round while it runs: CTF gathers and the idle deathmatch
	// waiting room both choose their next map themselves. The public lobby runs an
	// ordinary deathmatch rotation, so it keeps the normal map change.
	return sv.gather.enabled && !sv.gather.lobby
}

// Whether the Super Soldat Mates may run here: the dedicated SSM server, or an old
// gather/lobby built with the legacy waiting-games switch.
gather_ssm_available :: proc(g: ^Gather) -> bool {
	return g.ssm_only || g.waiting_games
}

// ---------------------------------------------------------------------------------
// Joining, queueing and leaving

// The seat a disconnected gather player left behind, by account: only that account can
// reclaim it while the gather is running.
gather_reserved_slot :: proc(sv: ^Server, account_id: i64) -> (game.Soldier_Id, bool) {
	if account_id == 0 || !sv.gather.enabled || !sv.gather.active do return 0, false
	for &player, i in sv.players {
		if player.reserved && !player.joined && player.account_id == account_id do return game.Soldier_Id(i), true
	}
	return 0, false
}

gather_hello :: proc(sv: ^Server, slot: game.Soldier_Id, queue_only := false) {
	player := &sv.players[slot]
	if player.peer == nil do return
	if sv.gather.ssm_only {
		// A dedicated SSM server sends no gather queue or pool: each player is put into
		// the free-for-all by the Hello handler, and the SSM state follows from that.
		return
	}
	if sv.gather.lobby {
		sv.gather.lobby_redirecting[slot] = false
		// JOIN PUBLIC GATHER connects with queue_only: it queues without joining the
		// lobby deathmatch until the player asks to. A direct public-server join enters
		// and respawns in the deathmatch at once.
		if !queue_only && !player.dm_joined && !player.gather_in_match {
			gather_dm_enter(sv, slot)
		}
	}
	gather_tell_state(sv, player.peer, slot)
	gather_tell_party(sv, player.peer, slot)
	if !sv.gather.lobby do gather_tell_pool(sv, player.peer)
	if gather_ssm_available(&sv.gather) do ssm_tell_state(sv, player.peer)
	if sv.gather.phase == .Results do gather_tell_summary(sv, player.peer)
	// A new online player changes the leaders' candidate lists; broadcast to everyone.
	sv.gather.dirty = true
}

gather_tell_pool :: proc(sv: ^Server, peer: net.Peer) {
	g := &sv.gather
	m := net.Msg_Gather_Pool{count = u8(g.map_count)}
	for i in 0 ..< g.map_count do m.maps[i] = g.maps[i]
	server_send_message(sv, peer, .Gather_Pool, net.msg_gather_pool, &m)
}

// A message a player sent on the gather channel. Only joined, signed-in players arrive
// here (the Hello check has already refused guests).
gather_action :: proc(sv: ^Server, slot: game.Soldier_Id, e: ^net.Event) {
	if !sv.gather.enabled do return
	if sv.gather.ssm_only {
		tell(sv, slot, "This server hosts Super Soldat Mates only.")
		return
	}
	b := net.buffer_reader(e.data[:e.size])
	kind: net.Msg_Kind
	m: net.Msg_Gather_Action
	net.msg_kind(&b, &kind)
	net.msg_gather_action(&b, &m)
	if !net.buffer_done(&b) do return
	player := &sv.players[slot]
	if !player.joined do return
	if player.account_id == 0 {
		if sv.gather.lobby {
			#partial switch m.action {
			case .Join_Deathmatch: gather_dm_join(sv, slot)
			case .Leave_Deathmatch: gather_dm_leave(sv, slot)
			}
		}
		return
	}
	if sv.gather.worker {
		#partial switch m.action {
		case .Join_Queue, .Join_Clan_Queue, .Join_Friend_Queue, .Start_Friend_Party, .Leave_Queue,
		     .Party_Invite, .Party_Accept, .Party_Decline, .Party_Leave:
			tell(sv, slot, "This is a gather match server; queue from the public lobby.")
			return
		}
	}
	switch m.action {
	case .Join_Queue:
		gather_public_queue_join(sv, slot)
	case .Join_Clan_Queue:
		gather_clan_queue_action(sv, slot)
	case .Join_Friend_Queue, .Start_Friend_Party:
		gather_party_start_friends(sv, slot)
	case .Leave_Queue:
		gather_queue_leave(sv, slot)
	case .Party_Invite:
		gather_party_invite(sv, slot, m.target)
	case .Party_Accept:
		gather_party_accept(sv, slot, m.target)
	case .Party_Decline:
		gather_party_decline(sv, slot, m.target)
	case .Party_Leave:
		gather_party_leave(sv, slot)
	case .Vote:
		gather_vote(sv, slot, m.map_index)
	case .Join_Deathmatch:
		gather_dm_join(sv, slot)
	case .Leave_Deathmatch:
		gather_dm_leave(sv, slot)
	case .Honour:
		gather_honour_set(sv, slot, m.target, true)
	case .Dishonour:
		gather_honour_set(sv, slot, m.target, false)
	case .Honour_Ready:
		gather_honour_ready_action(sv, slot)
	case .Accept_Gather:
		gather_accept_ready(sv, slot)
	case .Decline_Gather:
		gather_accept_decline(sv, slot)
	}
}

// A player gone from a running gather keeps their seat, team and stats for a reconnect;
// the match continues with the players still there. A player gone from the queue is
// simply removed. True when the seat was reserved for a reconnect.
gather_player_left :: proc(sv: ^Server, slot: game.Soldier_Id) -> (reserved: bool) {
	g := &sv.gather
	if !g.enabled do return false
	player := &sv.players[slot]
	player.dm_joined = false
	if g.lobby do g.lobby_redirecting[slot] = false
	ssm_player_left(sv, slot)
	// Party membership first: a leader disbands (unqueuing everyone), a member is removed
	// (and unqueued or the clan wait cancelled). A solo queued player is removed here.
	handled := gather_party_player_left(sv, slot)
	if !handled && player.gather_queued {
		gather_queue_remove(sv, slot)
	}
	if g.active && player.gather_in_match {
		reserved = true
		gather_say(sv, fmt.tprintf("%s disconnected; the gather continues. Use !p to pause, or reconnect to rejoin.", utils.short_string_text(&player.name)))
	}
	// Leaving changes the leaders' candidate lists and party/queue state for everyone.
	g.dirty = true
	return
}

// !cancel: a gather is cancelled only when a majority of each team (two of three) has
// said !cancel. Refused when the series is already decided; votes survive disconnects.
gather_cancel_command :: proc(sv: ^Server, slot: game.Soldier_Id, text: string) -> bool {
	word, _ := next_word(text)
	if !strings.equal_fold(word, "cancel") do return false
	g := &sv.gather
	if !g.enabled do return false
	if !g.active {
		tell(sv, slot, "No gather is being played.")
		return true
	}
	if g.phase == .Honour || g.phase == .Results {
		tell(sv, slot, "The gather has already been decided.")
		return true
	}
	player := &sv.players[slot]
	if !player.joined || !player.gather_in_match || !gather_roster_has(g, int(slot)) {
		tell(sv, slot, "Only the six players in the gather can cancel it.")
		return true
	}
	if g.cancel_votes[slot] {
		tell(sv, slot, "You already voted to cancel this gather.")
		return true
	}
	g.cancel_votes[slot] = true
	alpha, bravo := 0, 0
	for i in 0 ..< g.roster_count {
		roster_slot := g.roster[i]
		if !g.cancel_votes[roster_slot] do continue
		switch g.series_teams[roster_slot] {
		case .Alpha: alpha += 1
		case .Bravo: bravo += 1
		case .Draw, .None:
		}
	}
	if alpha >= GATHER_CANCEL_VOTES && bravo >= GATHER_CANCEL_VOTES {
		gather_abort(sv, fmt.tprintf("cancelled by team vote (Alpha %d/%d, Bravo %d/%d)", alpha, GATHER_CANCEL_VOTES, bravo, GATHER_CANCEL_VOTES))
		return true
	}
	gather_say(sv, fmt.tprintf("Cancel vote: Alpha %d/%d, Bravo %d/%d.", alpha, GATHER_CANCEL_VOTES, bravo, GATHER_CANCEL_VOTES))
	return true
}

// The two teams' yea counts in a roster vote.
@(private = "file")
gather_team_vote_count :: proc(g: ^Gather, votes: ^[MAX_PLAYERS]bool) -> (alpha, bravo: int) {
	for i in 0 ..< g.roster_count {
		roster_slot := g.roster[i]
		if !votes[roster_slot] do continue
		switch g.series_teams[roster_slot] {
		case .Alpha: alpha += 1
		case .Bravo: bravo += 1
		case .Draw, .None:
		}
	}
	return
}

@(private = "file")
gather_side_label :: proc(side: net.Gather_Side) -> string {
	switch side {
	case .Alpha: return "Alpha"
	case .Bravo: return "Bravo"
	case .Draw:  return "Draw"
	case .None:
	}
	return "none"
}

@(private = "file")
gather_side_team :: proc(side: net.Gather_Side) -> res.Team {
	switch side {
	case .Alpha: return .Alpha
	case .Bravo: return .Bravo
	case .Draw, .None:
	}
	return .None
}

// A gather forfeited by every player of one team: the opponent wins, MMR and the
// completed maps' stats are written, and the unfinished map is not recorded. The round is
// stopped so the honour screen sits over a frozen world.
@(private = "file")
gather_forfeit_gather :: proc(sv: ^Server, winner: net.Gather_Side) {
	g := &sv.gather
	if g.phase == .Playing {
		if g.map_start_hold do gather_map_start_clear(sv)
		if server_paused(sv) do server_pause(sv, false)
		game.round_stop_with_winner(&sv.game.round, gather_side_team(winner))
	}
	gather_finish_match(sv, winner, forfeit_by = .Bravo if winner == .Alpha else .Alpha)
}

// !ff: all three players of a team surrender the gather; the opponent wins it.
// !ffr: all three surrender the current map, only after a minute of actual round play;
// the opponent wins that map and the series continues. Both votes survive a voter's
// disconnect like !cancel, and !ff's votes last the whole gather while !ffr's reset on
// each map.
gather_forfeit_command :: proc(sv: ^Server, slot: game.Soldier_Id, text: string) -> bool {
	word, _ := next_word(text)
	lower := strings.to_lower(word, context.temp_allocator)
	if lower != "ff" && lower != "ffr" do return false
	g := &sv.gather
	if !g.enabled do return false
	if !g.active {
		tell(sv, slot, "No gather is being played.")
		return true
	}
	if g.phase == .Honour || g.phase == .Results {
		tell(sv, slot, "The gather has already been decided.")
		return true
	}
	player := &sv.players[slot]
	if !player.joined || !player.gather_in_match || !gather_roster_has(g, int(slot)) {
		tell(sv, slot, "Only the six players in the gather can forfeit.")
		return true
	}
	side := gather_side_of_team(player.team)
	if side != .Alpha && side != .Bravo {
		tell(sv, slot, "Only a team in the gather can forfeit.")
		return true
	}
	winner := net.Gather_Side.Bravo if side == .Alpha else net.Gather_Side.Alpha
	winner_team := gather_side_team(winner)
	if lower == "ff" {
		if g.ff_votes[slot] {
			tell(sv, slot, "You already voted to forfeit this gather.")
			return true
		}
		g.ff_votes[slot] = true
		alpha, bravo := gather_team_vote_count(g, &g.ff_votes)
		if (alpha if side == .Alpha else bravo) < GATHER_TEAM_SIZE {
			gather_say(sv, fmt.tprintf("Gather forfeit vote: Alpha %d/%d, Bravo %d/%d.", alpha, GATHER_TEAM_SIZE, bravo, GATHER_TEAM_SIZE))
			return true
		}
		gather_forfeit_gather(sv, winner)
		return true
	}
	if g.phase != .Playing {
		tell(sv, slot, "A map is not being played.")
		return true
	}
	if server_paused(sv) || g.map_start_hold {
		tell(sv, slot, "The round is paused; resume it before forfeiting the map.")
		return true
	}
	elapsed := sv.game.settings.time_limit - sv.game.round.time_left
	if elapsed < i32(60 * game.TICK_RATE) {
		left := 60 - max(elapsed, 0) / game.TICK_RATE
		tell(sv, slot, fmt.tprintf("A map can be forfeited only after one minute of play (%d seconds left).", left))
		return true
	}
	if g.ffr_votes[slot] {
		tell(sv, slot, "You already voted to forfeit this map.")
		return true
	}
	g.ffr_votes[slot] = true
	alpha, bravo := gather_team_vote_count(g, &g.ffr_votes)
	if (alpha if side == .Alpha else bravo) < GATHER_TEAM_SIZE {
		gather_say(sv, fmt.tprintf("Map %d forfeit vote: Alpha %d/%d, Bravo %d/%d.", g.map_number, alpha, GATHER_TEAM_SIZE, bravo, GATHER_TEAM_SIZE))
		return true
	}
	gather_say(sv, fmt.tprintf("Map %d forfeited by %s: %s wins the map.", g.map_number, gather_side_label(side), gather_side_label(winner)))
	game.round_stop_with_winner(&sv.game.round, winner_team)
	return true
}

// ---------------------------------------------------------------------------------
// Starting a gather and balancing the teams

// A public queue is full: open its accept window. A lobby waits for a free worker first;
// a standalone gather server opens it straight away. Teams are balanced only after all
// six accept. A clan match has its own fixed teams and enters the same window from
// gather_clan_queue_action.
gather_start_match :: proc(sv: ^Server) {
	g := &sv.gather
	if g.queue_count != GATHER_QUEUE_SIZE || g.active || g.phase != .Idle do return
	if g.queue_kind != .Open do return
	if g.lobby && !gather_lobby_assign_available(sv) do return
	gather_accept_start(sv)
}

// How long `slot` must still wait before queueing again after letting the accept window
// run out; 0 when they may queue now. Kept by account, so reconnecting doesn't help.
gather_accept_cooldown_left :: proc(sv: ^Server, slot: game.Soldier_Id) -> int {
	account := sv.players[slot].account_id
	if account == 0 do return 0
	for i in 0 ..< MAX_PLAYERS {
		c := &sv.gather.accept_cooldowns[i]
		if c.account_id != account do continue
		if i64(sv.ticks) >= i64(c.until) {
			c^ = {}
			return 0
		}
		return int((c.until - sv.ticks + game.TICK_RATE - 1) / game.TICK_RATE)
	}
	return 0
}

// Put `slot`'s account on the accept cooldown for GATHER_ACCEPT_COOLDOWN_SECONDS.
gather_accept_cooldown_set :: proc(sv: ^Server, slot: game.Soldier_Id) {
	account := sv.players[slot].account_id
	if account == 0 do return
	until := sv.ticks + u32(GATHER_ACCEPT_COOLDOWN_SECONDS * game.TICK_RATE)
	free := -1
	oldest := 0
	for i in 0 ..< MAX_PLAYERS {
		c := &sv.gather.accept_cooldowns[i]
		if c.account_id == account {
			c.until = until
			return
		}
		if c.account_id == 0 || i64(sv.ticks) >= i64(c.until) {
			if free < 0 do free = i
		}
		if c.account_id != 0 && (sv.gather.accept_cooldowns[oldest].account_id == 0 || c.until < sv.gather.accept_cooldowns[oldest].until) {
			oldest = i
		}
	}
	if free < 0 do free = oldest
	sv.gather.accept_cooldowns[free] = {account_id = account, until = until}
}

// If `slot` is on the accept cooldown, tell them how long is left and return true.
gather_accept_cooldown_refuse :: proc(sv: ^Server, slot: game.Soldier_Id) -> bool {
	seconds := gather_accept_cooldown_left(sv, slot)
	if seconds <= 0 do return false
	tell(sv, slot, fmt.tprintf("You didn't accept the last gather in time. You can queue again in %d seconds.", seconds))
	return true
}

// A full queue (public or clan) opens the 20-second accept window. Public teams are
// computed only after all six accept, and a clan's fixed teams are not shown in the popup
// either, so nobody sees their side during the accept countdown.
gather_accept_start :: proc(sv: ^Server) {
	g := &sv.gather
	if g.phase != .Idle || g.active || g.queue_count != GATHER_QUEUE_SIZE do return
	if g.queue_kind != .Open && g.queue_kind != .Clan do return
	for i in 0 ..< GATHER_QUEUE_SIZE {
		slot := g.queue[i]
		if player_present(&sv.players[slot]) do continue
		if party, in_party := gather_party_of(g, slot); in_party {
			if party.leader == slot do gather_party_dissolve(sv, slot, "")
			else do gather_party_remove_member(sv, slot, "")
		} else {
			gather_queue_remove(sv, slot)
		}
		g.dirty = true
		return
	}
	g.phase = .Accept
	g.accept_deadline = sv.ticks + u32(GATHER_ACCEPT_SECONDS * game.TICK_RATE)
	g.accept_done = {}
	g.dirty = true
	gather_say(sv, "Gather ready! All six players have %d seconds to accept.", GATHER_ACCEPT_SECONDS)
}

gather_accept_ready :: proc(sv: ^Server, slot: game.Soldier_Id) {
	g := &sv.gather
	if g.phase != .Accept do return
	if int(slot) >= MAX_PLAYERS || !sv.players[slot].gather_queued do return
	g.accept_done[slot] = true
	g.dirty = true
	for i in 0 ..< g.queue_count {
		if !g.accept_done[g.queue[i]] do return
	}
	kind := g.queue_kind
	g.phase = .Idle
	g.accept_deadline = 0
	g.accept_done = {}
	switch kind {
	case .Clan:
		_ = gather_start_clan_ready(sv)
	case .Open, .Friends:
		if !gather_start_public_ready(sv) {
			if g.lobby do gather_say(sv, "No gather server is free right now; the queue stays open.")
			g.dirty = true
		}
	}
}

gather_accept_decline :: proc(sv: ^Server, slot: game.Soldier_Id) {
	g := &sv.gather
	if g.phase != .Accept do return
	if int(slot) >= MAX_PLAYERS || !sv.players[slot].gather_queued do return
	was_clan := g.queue_kind == .Clan
	name := utils.short_string_text(&sv.players[slot].name)
	if party, in_party := gather_party_of(g, slot); in_party && party.queued {
		gather_party_unqueue(sv, party)
	} else {
		gather_queue_remove(sv, slot)
	}
	g.phase = .Idle
	g.accept_deadline = 0
	g.accept_done = {}
	if was_clan {
		gather_say(sv, "%s declined the gather; the clan queue reopened.", name)
	} else {
		gather_say(sv, "%s declined the gather; the queue reopened.", name)
	}
	g.dirty = true
}

gather_accept_timeout :: proc(sv: ^Server) {
	g := &sv.gather
	if g.phase != .Accept do return
	remove: [GATHER_QUEUE_SIZE]game.Soldier_Id
	remove_count := 0
	for i in 0 ..< g.queue_count {
		slot := g.queue[i]
		if !g.accept_done[slot] {
			remove[remove_count] = slot
			remove_count += 1
		}
	}
	for i in 0 ..< remove_count {
		slot := remove[i]
		gather_accept_cooldown_set(sv, slot)
		if party, in_party := gather_party_of(g, slot); in_party && party.queued {
			gather_party_unqueue(sv, party)
		} else {
			gather_queue_remove(sv, slot)
		}
	}
	g.phase = .Idle
	g.accept_deadline = 0
	g.accept_done = {}
	gather_say(sv, "Gather acceptance timed out; players who didn't accept left the queue.")
	g.dirty = true
}

// The six have accepted: balance the public queue and launch.
gather_start_public_ready :: proc(sv: ^Server) -> bool {
	g := &sv.gather
	if g.queue_count != GATHER_QUEUE_SIZE || g.active do return false
	if g.queue_kind != .Open do return false
	// A queued player gone (normally leaving removed them already): drop the stale entry
	// (and its party, which can no longer be whole) and reopen the queue.
	for i in 0 ..< GATHER_QUEUE_SIZE {
		slot := g.queue[i]
		if player_present(&sv.players[slot]) do continue
		if party, in_party := gather_party_of(g, slot); in_party {
			if party.leader == slot {
				gather_party_dissolve(sv, slot, "")
			} else {
				gather_party_remove_member(sv, slot, "")
			}
		} else {
			gather_queue_remove(sv, slot)
		}
		g.dirty = true
		return false
	}
	slots := g.queue
	alpha_mask := gather_balance(slots, &sv.players, &g.party_of)
	roster: [net.GATHER_ROSTER_MAX]game.Soldier_Id
	alpha_count, bravo_count := 0, 0
	for i in 0 ..< GATHER_QUEUE_SIZE {
		if alpha_mask & (u32(1) << uint(i)) != 0 {
			roster[alpha_count] = slots[i]
			alpha_count += 1
		}
	}
	for i in 0 ..< GATHER_QUEUE_SIZE {
		if alpha_mask & (u32(1) << uint(i)) == 0 {
			roster[alpha_count + bravo_count] = slots[i]
			bravo_count += 1
		}
	}
	if alpha_count != 3 || bravo_count != 3 {
		log.error("gather: the queued parties can't be split into two teams of three")
		gather_say(sv, "The queued parties can't be split into two teams of three; the queue stays open.")
		return false
	}
	// Captains: the highest MMR on each team, the lower queue order breaking a tie.
	alpha_captain, bravo_captain := -1, -1
	for i in 0 ..< GATHER_QUEUE_SIZE {
		slot := roster[i]
		team := net.Gather_Side.Alpha if i < alpha_count else .Bravo
		captain := &alpha_captain if team == .Alpha else &bravo_captain
		if captain^ < 0 || sv.players[slot].mmr > sv.players[roster[captain^]].mmr do captain^ = i
	}
	return gather_launch_match(sv, roster, alpha_count, alpha_captain, bravo_captain)
}

// A clan queue's six accepted: the waiting party is Alpha and the challenger Bravo (no
// MMR balancing); each party's highest-MMR player is its captain. If the launch fails,
// both parties are unqueued (keeping them formed) and the clan queue reopens.
gather_start_clan_ready :: proc(sv: ^Server) -> bool {
	g := &sv.gather
	if g.queue_count != GATHER_QUEUE_SIZE || g.queue_kind != .Clan || g.active do return false
	for i in 0 ..< GATHER_QUEUE_SIZE {
		if !player_present(&sv.players[g.queue[i]]) do return false
	}
	roster: [net.GATHER_ROSTER_MAX]game.Soldier_Id
	for i in 0 ..< GATHER_QUEUE_SIZE do roster[i] = g.queue[i]
	alpha_captain := 0
	for i in 1 ..< net.GATHER_PARTY_MAX {
		if sv.players[roster[i]].mmr > sv.players[roster[alpha_captain]].mmr do alpha_captain = i
	}
	bravo_captain := net.GATHER_PARTY_MAX
	for i in 1 ..< net.GATHER_PARTY_MAX {
		idx := net.GATHER_PARTY_MAX + i
		if sv.players[roster[idx]].mmr > sv.players[roster[bravo_captain]].mmr do bravo_captain = idx
	}
	if gather_launch_match(sv, roster, net.GATHER_PARTY_MAX, alpha_captain, bravo_captain) do return true
	// The launch failed (no free worker or a database error): release both clans from
	// the queue, keeping their parties formed so they can enter again.
	for g.queue_count > 0 {
		slot := g.queue[0]
		if party, in_party := gather_party_of(g, slot); in_party && party.queued {
			gather_party_unqueue(sv, party)
		} else {
			gather_queue_remove(sv, slot)
		}
	}
	g.dirty = true
	if g.lobby do gather_say(sv, "No gather server is free right now; the clan queue is open again.")
	return false
}

// Start a gather from the six roster slots, Alpha's three first and Bravo's three after.
// The caller picked the teams (MMR-balanced public, or the two clans of a clan match) and
// the captains' roster indexes. Writes the match row; on success sets up the series, clears
// the queue and dissolves all parties. False (nothing entered) if the database write fails.
gather_launch_match :: proc(sv: ^Server, roster: [net.GATHER_ROSTER_MAX]game.Soldier_Id, alpha_count, alpha_captain, bravo_captain: int) -> bool {
	g := &sv.gather
	if g.active do return false
	for i in 0 ..< GATHER_QUEUE_SIZE {
		if !player_present(&sv.players[roster[i]]) do return false
	}
	if g.lobby do return gather_lobby_assign(sv, roster, alpha_count, alpha_captain, bravo_captain)
	gather_dm_interrupt(sv, "gather")
	// Mark the six before the database is touched; on failure the queue stays open.
	begin_ok := gather_db_begin(&g.db)
	if begin_ok {
		begin_ok = gather_db_start_match_row(g, sv, roster, alpha_count, alpha_captain, bravo_captain)
		if begin_ok do begin_ok = gather_db_commit(&g.db)
	}
	if !begin_ok {
		gather_db_rollback(&g.db)
		gather_say(sv, "The gather couldn't be saved; the queue stays open.")
		return false
	}
	// A gather starting cancels the waiting-room minigame without rating an unfinished match.
	ssm_cancel(sv)
	g.roster = roster
	g.roster_count = GATHER_QUEUE_SIZE
	g.active = true
	g.series_accounts = {}
	g.series_names = {}
	g.series_teams = {}
	g.series_mmr = {}
	g.series_stats = {}
	g.series_rating = {}
	g.rating_ready = false
	for &pick in g.honour_pick do pick = net.GATHER_HONOUR_NONE
	for &pick in g.dishonour_pick do pick = net.GATHER_HONOUR_NONE
	g.honour_ready = {}
	g.honour_received = {}
	g.dishonour_received = {}
	g.match_started = i64(time.to_unix_seconds(time.now()))
	g.map_number = 0
	g.picking_map = 1
	g.alpha_wins, g.bravo_wins, g.drawn_maps, g.maps_played = 0, 0, 0, 0
	g.map_results, g.map_picks, g.map_decider = {}, {}, {}
	g.map_names = {}
	g.final_winner = .None
	for i in 0 ..< GATHER_QUEUE_SIZE {
		slot := roster[i]
		player := &sv.players[slot]
		team := res.Team.Alpha if i < alpha_count else res.Team.Bravo
		player.gather_queued = false
		player.gather_in_match = true
		player.gather_captain = i == alpha_captain || i == bravo_captain
		player.team = team
		player.chose_team = true
		player_place(sv, slot, team)
		g.mmr_before[slot] = player.mmr
		g.series_accounts[slot] = player.account_id
		g.series_names[slot] = player.name
		g.series_teams[slot] = .Alpha if team == res.Team.Alpha else .Bravo
		g.series_mmr[slot] = player.mmr
		g.stats[slot] = {}
	}
	// Clear the queue and dissolve all waiting-room parties; the six are now the roster.
	g.queue_count = 0
	gather_queue_reset_mode(g)
	gather_parties_reset(g)
	g.recent_damage = {}
	g.recent_damage_amount = {}
	g.damage_seq = 0
	g.map_events = {}
	g.map_event_count = 0
	gather_scoring_reset(g)
	if !gather_choose_map_pool(g) do log.error("gather: the 15-map vote pool couldn't be refreshed")
	for &player in sv.players {
		if player.joined do gather_tell_pool(sv, player.peer)
	}
	// Alpha opens the voting.
	g.phase = .Vote
	g.vote_team = .Alpha
	g.vote_all = false
	g.vote_candidates = (u16(1) << uint(net.GATHER_POOL_MAX)) - 1
	g.vote_deadline = sv.ticks + u32(GATHER_PICK_SECONDS * game.TICK_RATE)
	g.votes = {}
	g.cancel_votes = {}
	g.ff_votes = {}
	g.ffr_votes = {}
	g.dirty = true
	gather_say(sv, "Gather #%d formed. Alpha opens the map vote for map 1.", g.match_id)
	gather_say_team(sv, .Alpha, "Alpha")
	gather_say_team(sv, .Bravo, "Bravo")
	gather_say(sv, "Alpha has %d seconds to vote on map 1.", GATHER_PICK_SECONDS)
	return true
}

// The split of three and three with the smallest MMR-sum difference that keeps every
// queued friend party whole. Bit i set means slot i of the six goes to Alpha; the lowest
// such mask wins ties, so with no parties this is exactly the old balance.
@(private = "file")
gather_balance :: proc(slots: [GATHER_QUEUE_SIZE]game.Soldier_Id, players: ^[MAX_PLAYERS]Player, party_of: ^[MAX_PLAYERS]Maybe(game.Soldier_Id)) -> u32 {
	mmr: [GATHER_QUEUE_SIZE]i32
	for i in 0 ..< GATHER_QUEUE_SIZE do mmr[i] = players[slots[i]].mmr
	best_mask: u32
	best_diff: i64 = max(i64)
	for mask in u32(0) ..< u32(1 << 6) {
		count := 0
		alpha, bravo: i64 = 0, 0
		for i in 0 ..< GATHER_QUEUE_SIZE {
			if mask & (1 << uint(i)) != 0 {
				count += 1
				alpha += i64(mmr[i])
			} else {
				bravo += i64(mmr[i])
			}
		}
		if count != 3 do continue
		// Every party in the queue must land on one side together.
		whole := true
		for i in 0 ..< GATHER_QUEUE_SIZE {
			leader, has := party_of[slots[i]].?
			if !has do continue
			for j in i + 1 ..< GATHER_QUEUE_SIZE {
				other, other_has := party_of[slots[j]].?
				if !other_has || other != leader do continue
				if ((mask >> uint(i)) & 1) != ((mask >> uint(j)) & 1) {
					whole = false
					break
				}
			}
			if !whole do break
		}
		if !whole do continue
		diff := alpha - bravo
		if diff < 0 do diff = -diff
		if diff < best_diff {
			best_diff = diff
			best_mask = mask
		}
	}
	return best_mask
}

@(private = "file")
gather_say_team :: proc(sv: ^Server, team: net.Gather_Side, label: string) {
	g := &sv.gather
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%s:", label)
	first := true
	for i in 0 ..< g.roster_count {
		slot := g.roster[i]
		side := gather_side_of_team(sv.players[slot].team)
		if side != team do continue
		if first do strings.write_string(&b, " ")
		if !first do strings.write_string(&b, ", ")
		first = false
		strings.write_string(&b, utils.short_string_text(&sv.players[slot].name))
		if sv.players[slot].gather_captain do strings.write_string(&b, " (captain)")
	}
	server_say_kind(sv, .Game, {}, strings.to_string(b))
}

gather_say :: proc(sv: ^Server, format: string, args: ..any) {
	server_say_kind(sv, .Game, {}, fmt.tprintf(format, ..args))
}

// ---------------------------------------------------------------------------------
// The map votes

gather_vote :: proc(sv: ^Server, slot: game.Soldier_Id, map_index: u8) {
	g := &sv.gather
	player := &sv.players[slot]
	if !g.active || g.phase != .Vote || !player.gather_in_match do return
	if !g.vote_all && gather_side_of_team(player.team) != g.vote_team do return
	if int(map_index) >= net.GATHER_POOL_MAX || g.vote_candidates & (u16(1) << uint(map_index)) == 0 do return
	g.votes[slot] = map_index + 1
	g.dirty = true
}

@(private = "file")
gather_start_vote :: proc(sv: ^Server, map_number: int, team: net.Gather_Side, all := false) {
	g := &sv.gather
	g.phase = .Vote
	g.picking_map = map_number
	g.vote_team = team
	g.vote_all = all
	g.vote_deadline = sv.ticks + u32(GATHER_PICK_SECONDS * game.TICK_RATE)
	g.votes = {}
	// Every pool map except those already picked in this series.
	mask: u16
	for i in 0 ..< g.map_count {
		taken := false
		for m in 0 ..< 2 {
			if g.map_names[m].length != 0 && utils.short_string_text(&g.map_names[m]) == utils.short_string_text(&g.maps[i]) do taken = true
		}
		if !taken do mask |= u16(1) << uint(i)
	}
	g.vote_candidates = mask
	g.dirty = true
	if all {
		gather_say(sv, "No team has two map wins. All six players have %d seconds to vote on map %d.", GATHER_PICK_SECONDS, map_number)
	} else if team == .Alpha {
		gather_say(sv, "Alpha has %d seconds to vote on map %d.", GATHER_PICK_SECONDS, map_number)
	} else {
		gather_say(sv, "Bravo has %d seconds to vote on map %d.", GATHER_PICK_SECONDS, map_number)
	}
}

@(private = "file")
gather_vote_unanimous :: proc(sv: ^Server) -> bool {
	g := &sv.gather
	first: u8
	voters := 0
	for i in 0 ..< g.roster_count {
		slot := g.roster[i]
		if !sv.players[slot].joined || !sv.players[slot].gather_in_match do continue
		if !g.vote_all && gather_side_of_team(sv.players[slot].team) != g.vote_team do continue
		vote := g.votes[slot]
		if vote == 0 || g.vote_candidates & (u16(1) << uint(vote - 1)) == 0 do return false
		if first == 0 {
			first = vote
		} else if vote != first {
			return false
		}
		voters += 1
	}
	return voters > 0
}

@(private = "file")
gather_resolve_vote :: proc(sv: ^Server) {
	g := &sv.gather
	counts: [net.GATHER_POOL_MAX]u8
	for i in 0 ..< g.roster_count {
		slot := g.roster[i]
		if !g.vote_all && gather_side_of_team(sv.players[slot].team) != g.vote_team do continue
		vote := g.votes[slot]
		if vote != 0 && g.vote_candidates & (u16(1) << uint(vote - 1)) != 0 do counts[vote - 1] += 1
	}
	best: u8
	for i in 0 ..< g.map_count {
		if g.vote_candidates & (u16(1) << uint(i)) == 0 do continue
		if counts[i] > best do best = counts[i]
	}
	tied: [net.GATHER_POOL_MAX]int
	tied_count := 0
	if best == 0 {
		// No one voted: every candidate is tied.
		for i in 0 ..< g.map_count {
			if g.vote_candidates & (u16(1) << uint(i)) != 0 {
				tied[tied_count] = i
				tied_count += 1
			}
		}
	} else {
		for i in 0 ..< g.map_count {
			if g.vote_candidates & (u16(1) << uint(i)) != 0 && counts[i] == best {
				tied[tied_count] = i
				tied_count += 1
			}
		}
	}
	chosen := tied[0]
	if tied_count > 1 {
		if g.vote_all {
			// Six equal votes have no captain: draw one of the tied maps.
			chosen = tied[game.rng_below(&g.rng, tied_count)]
		} else {
			// The captain's vote decides a tie when it is for one of the tied maps.
			chosen = -1
			for i in 0 ..< g.roster_count {
				slot := g.roster[i]
				if gather_side_of_team(sv.players[slot].team) != g.vote_team || !sv.players[slot].gather_captain do continue
				vote := int(g.votes[slot]) - 1
				if vote >= 0 {
					for t in 0 ..< tied_count do if tied[t] == vote do chosen = vote
				}
			}
			if chosen < 0 do chosen = tied[game.rng_below(&g.rng, tied_count)]
		}
	}
	name := utils.short_string_text(&g.maps[chosen])
	if g.picking_map == 1 {
		gather_say(sv, "Alpha picked %s for map 1.", name)
	} else if g.picking_map == 2 {
		gather_say(sv, "Bravo picked %s for map 2.", name)
	} else if g.vote_all {
		gather_say(sv, "All six players picked %s for map 3.", name)
	}
	gather_begin_map(sv, chosen, g.picking_map, g.vote_team, false)
}

// ---------------------------------------------------------------------------------
// Playing a map, ending it and choosing what comes next

@(private = "file")
gather_begin_map :: proc(sv: ^Server, pool_index, map_number: int, pick_team: net.Gather_Side, decider: bool) {
	g := &sv.gather
	if pool_index < 0 || pool_index >= g.map_count || map_number < 1 || map_number > 3 do return
	g.map_number = map_number
	utils.short_string_set(&g.map_names[map_number - 1], utils.short_string_text(&g.maps[pool_index]))
	if decider {
		g.map_picks[map_number - 1] = .None
		g.map_decider[map_number - 1] = true
	} else {
		g.map_picks[map_number - 1] = pick_team
		g.map_decider[map_number - 1] = false
	}
	g.map_results[map_number - 1] = .None
	g.phase = .Playing
	g.vote_all = false
	g.votes = {}
	g.ffr_votes = {}
	g.vote_candidates = 0
	g.stats = {}
	g.weapon_stats = {}
	g.recent_damage = {}
	g.recent_damage_amount = {}
	g.damage_seq = 0
	g.map_events = {}
	g.map_event_count = 0
	gather_scoring_reset(g)
	g.map_started = sv.ticks
	g.dirty = true
	if !gather_db_set_map(g, map_number, utils.short_string_text(&g.map_names[map_number - 1]), pick_team, decider) {
		log.error("gather: the map couldn't be recorded")
	}
	sv.next_round = false
	sv.ending_told = false
	sv.chosen_map = {}
	sv.pending_map = {}
	sv.settings.mode = .CTF
	sv.game.settings.mode = .CTF
	if !round_start(sv, utils.short_string_text(&g.map_names[map_number - 1])) {
		log.errorf("gather: %s couldn't be started", utils.short_string_text(&g.map_names[map_number - 1]))
		gather_abort(sv, "the next map couldn't be loaded")
		return
	}
	// Every gather map starts with a 10-second ready-up hold: the round is paused with the
	// client's map-start marker, and Msg_Gather_State.vote_seconds carries the countdown.
	if game.round_pause(&sv.game.round, true) {
		g.map_start_hold = true
		g.map_start_deadline = sv.ticks + u32(GATHER_MAP_START_SECONDS * game.TICK_RATE)
		g.dirty = true
		pause_broadcast(sv, true, net.PAUSE_MAP_START, {})
	}
}

// Forget the map-start hold (the round itself is paused/unpaused by the caller). Called
// on map end, reset/abort, a new round, a gather interrupt, and an admin unpause.
gather_map_start_clear :: proc(sv: ^Server) {
	sv.gather.map_start_hold = false
	sv.gather.map_start_deadline = 0
}

@(private = "file")
gather_dm_pick_map :: proc(sv: ^Server) -> string {
	g := &sv.gather
	if g.dm_map_count == 0 do return ""
	index := game.rng_below(&g.rng, g.dm_map_count)
	if g.dm_map_count > 1 {
		current := utils.short_string_text(&sv.map_name)
		if current != "" && utils.short_string_text(&g.dm_maps[index]) == current {
			index = (index + 1 + game.rng_below(&g.rng, g.dm_map_count - 1)) %% g.dm_map_count
		}
	}
	return utils.short_string_text(&g.dm_maps[index])
}

@(private = "file")
gather_start_idle_round :: proc(sv: ^Server) -> bool {
	g := &sv.gather
	if g.dm_map_count == 0 do return false
	next := utils.short_string_text(&sv.pending_map)
	if next == "" do next = gather_dm_pick_map(sv)
	if next == "" do return false
	sv.next_round = false
	sv.ending_told = false
	sv.chosen_map = {}
	sv.settings.mode = .Deathmatch
	sv.game.settings.mode = .Deathmatch
	if !round_start(sv, next) do return false
	sv.pending_map = {}
	gather_dm_begin_round(sv)
	if gather_dm_count(sv) < 2 do pause_dm_set(sv, true)
	g.dirty = true
	return true
}

// ---------------------------------------------------------------------------------
// The deathmatch waiting room

// How many signed-in players have opted in to the idle deathmatch right now.
@(private = "file")
gather_dm_count :: proc(sv: ^Server) -> int {
	n := 0
	for &player in sv.players do if player.joined && player.dm_joined do n += 1
	return n
}

// The opted-in player's record for the map being played, or nil when it isn't one.
@(private = "file")
gather_dm_participant :: proc(sv: ^Server, slot: game.Soldier_Id) -> ^Gather_DM_Player {
	g := &sv.gather
	if int(slot) >= MAX_PLAYERS do return nil
	player := &sv.players[slot]
	if !player.joined || player.account_id == 0 do return nil
	if sv.gather.enabled && !sv.gather.lobby && !player.dm_joined do return nil
	if !sv.gather.enabled && !sv.gather.stats_enabled do return nil
	for i in 0 ..< g.dm_player_count {
		if g.dm_players[i].account_id == player.account_id do return &g.dm_players[i]
	}
	return nil
}

@(private = "file")
gather_dm_begin_round :: proc(sv: ^Server) {
	g := &sv.gather
	g.dm_players = {}
	g.dm_player_count = 0
	for &player in sv.players {
		if !player.joined do continue
		if sv.gather.enabled && !sv.gather.lobby {
			if !player.dm_joined do continue
		} else if (!sv.gather.enabled && !sv.gather.stats_enabled) || player.account_id == 0 {
			continue
		}
		if g.dm_player_count >= len(g.dm_players) do break
		g.dm_players[g.dm_player_count] = {account_id = player.account_id, name = player.name}
		g.dm_player_count += 1
	}
	g.dm_started_at = i64(time.to_unix_seconds(time.now()))
	g.dm_recorded = false
}

@(private = "file")
gather_dm_add_player :: proc(g: ^Gather, player: ^Player) {
	for i in 0 ..< g.dm_player_count {
		if g.dm_players[i].account_id == player.account_id {
			g.dm_players[i].name = player.name
			return
		}
	}
	if g.dm_player_count >= len(g.dm_players) do return
	g.dm_players[g.dm_player_count] = {account_id = player.account_id, name = player.name}
	g.dm_player_count += 1
}

gather_dm_join :: proc(sv: ^Server, slot: game.Soldier_Id) {
	g := &sv.gather
	player := &sv.players[slot]
	if !g.waiting_games {
		tell(sv, slot, "The gather server no longer has a waiting-room deathmatch; use the dedicated Deathmatch server.")
		return
	}
	if g.active || g.phase != .Idle {
		tell(sv, slot, "Deathmatch opens while the gather is idle.")
		return
	}
	if ssm_is_participant(&g.ssm, u8(slot)) {
		tell(sv, slot, "Leave the Super Soldat Mates before joining the deathmatch.")
		return
	}
	if player.dm_joined || player.gather_in_match do return
	gather_dm_enter(sv, slot)
	tell(sv, slot, "Joined the deathmatch waiting room. You stay in the gather queue.")
}

// Put `slot` into the idle deathmatch on the free-for-all team and respawn its soldier.
@(private = "file")
gather_dm_enter :: proc(sv: ^Server, slot: game.Soldier_Id) {
	g := &sv.gather
	player := &sv.players[slot]
	player.dm_joined = true
	player.team = .None
	player.chose_team = true
	if player.account_id != 0 do gather_dm_add_player(g, player)
	player_place(sv, slot, .None)
	if gather_dm_count(sv) >= 2 do pause_dm_set(sv, false)
	g.dirty = true
}

gather_dm_leave :: proc(sv: ^Server, slot: game.Soldier_Id) {
	g := &sv.gather
	player := &sv.players[slot]
	if !player.dm_joined do return
	player.dm_joined = false
	player.team = .Spectator
	player.chose_team = false
	player_place(sv, slot, .Spectator)
	if !g.lobby && gather_dm_count(sv) < 2 do pause_dm_set(sv, true)
	g.dirty = true
	tell(sv, slot, "Left the deathmatch waiting room.")
}

// A gather is forming, or the server is stopping: save the deathmatch map if it hasn't
// been saved, freeze it if it was being played, and take everyone back to spectator.
// The gather's six are placed on their teams immediately afterwards.
gather_dm_interrupt :: proc(sv: ^Server, reason: string) {
	g := &sv.gather
	if g.active || g.phase != .Idle do return
	// A gather forming also ends the waiting-room minigame without rating an unfinished
	// match; the gather's six are placed on their teams immediately afterwards.
	if g.ssm.active do ssm_cancel(sv)
	playing := g.dm_player_count > 0 || gather_dm_count(sv) > 0
	if g.dm_player_count > 0 && !g.dm_recorded {
		if !gather_dm_finalize(sv, reason) do log.error("gather: the deathmatch waiting-room map couldn't be saved")
	}
	if playing {
		if _, ended := sv.game.round.phase.(game.Ended); !ended do game.round_stop(&sv.game.round)
	}
	// The waiting room is over: its own hold and any player's pause on it end with it.
	sv.pause_owner = nil
	sv.pause_dm = false
	sv.pause_deadline = 0
	sv.pause_resume_deadline = 0
	sv.pause_resume_sent = 0
	for &player, i in sv.players {
		if !player.joined || !player.dm_joined do continue
		player.dm_joined = false
		player.team = .Spectator
		player.chose_team = false
		player_place(sv, game.Soldier_Id(i), .Spectator)
	}
	g.dm_players = {}
	g.dm_player_count = 0
	g.dm_recorded = true
	g.dirty = true
}

// One tick while the gather is idle: keep the DM clock in step with the number of
// players, record a map that reached five minutes, and roll the next random map. It runs
// alongside SSM: the two mini-games are independent.
@(private = "file")
gather_dm_tick :: proc(sv: ^Server) {
	g := &sv.gather
	if g.active || g.phase != .Idle do return
	round := &sv.game.round
	count := gather_dm_count(sv)
	if _, playing := round.phase.(game.Playing); playing {
		if count < 2 do pause_dm_set(sv, true)
	} else if _, paused := round.phase.(game.Paused); paused {
		if count >= 2 do pause_dm_set(sv, false)
	}
	if _, ended := round.phase.(game.Ended); ended {
		if !g.dm_recorded {
			if !gather_dm_finalize(sv, "time") do log.error("gather: the deathmatch map couldn't be saved")
		}
		if !sv.ending_told {
			next := gather_dm_pick_map(sv)
			utils.short_string_set(&sv.pending_map, next)
			sv.ending_told = true
			tell_map_change(sv, nil)
			log.infof("deathmatch next map: %s", next)
		}
		if game.round_over(round) {
			if !gather_start_idle_round(sv) do log.error("gather: the next deathmatch map couldn't be loaded")
		}
	}
}

@(private = "file")
gather_reset_idle :: proc(sv: ^Server) {
	g := &sv.gather
	if g.worker do gather_worker_match_end(sv)
	for &player, i in sv.players {
		if player.reserved {
			player = {} // a reserved seat is only for its gathering; the next queue starts fresh
			continue
		}
		if !player.joined do continue
		player.dm_joined = false
		player.gather_in_match = false
		player.gather_captain = false
		player.gather_queued = false
		if player.team != .Spectator || player.chose_team {
			player.chose_team = false
			player.team = .Spectator
			player_place(sv, game.Soldier_Id(i), .Spectator)
		}
	}
	g.active = false
	g.phase = .Idle
	gather_map_start_clear(sv)
	g.match_id = 0
	g.match_started = 0
	g.queue_count = 0
	gather_queue_reset_mode(g)
	gather_parties_reset(g)
	ssm_reset(sv)
	g.roster_count = 0
	g.map_number = 0
	g.picking_map = 0
	g.map_names = {}
	g.map_results = {}
	g.map_picks = {}
	g.map_decider = {}
	g.maps_played = 0
	g.alpha_wins, g.bravo_wins, g.drawn_maps = 0, 0, 0
	g.votes = {}
	g.cancel_votes = {}
	g.ff_votes = {}
	g.ffr_votes = {}
	g.vote_candidates = 0
	g.vote_team = .None
	g.vote_all = false
	g.final_winner = .None
	g.stats = {}
	g.weapon_stats = {}
	g.recent_damage = {}
	g.recent_damage_amount = {}
	g.damage_seq = 0
	g.map_events = {}
	g.map_event_count = 0
	gather_scoring_reset(g)
	g.series_accounts = {}
	g.series_names = {}
	g.series_teams = {}
	g.series_mmr = {}
	g.series_stats = {}
	g.series_rating = {}
	g.rating_ready = false
	for &pick in g.honour_pick do pick = net.GATHER_HONOUR_NONE
	for &pick in g.dishonour_pick do pick = net.GATHER_HONOUR_NONE
	g.honour_ready = {}
	g.honour_received = {}
	g.dishonour_received = {}
	g.dirty = true
	if !gather_start_idle_round(sv) do log.error("gather: the idle map couldn't be loaded")
}

// The round ended: write this map and its players, then open the Bravo vote, open the
// all-six vote for map 3, or finish the series.
@(private = "file")
gather_map_finished :: proc(sv: ^Server) {
	g := &sv.gather
	if !g.active || g.phase != .Playing do return
	if g.map_start_hold {
		gather_map_start_clear(sv)
		game.round_pause(&sv.game.round, false)
		pause_broadcast(sv, false, net.PAUSE_MAP_START, {})
	}
	map_number := g.map_number
	if map_number < 1 || map_number > 3 do return
	g.ffr_votes = {}
	ended, is_ended := sv.game.round.phase.(game.Ended)
	if !is_ended do return
	winner: net.Gather_Side
	switch ended.winner {
	case .Alpha: winner = .Alpha
	case .Bravo: winner = .Bravo
	case .None, .Charlie, .Delta, .Spectator: winner = .Draw
	}
	alpha_caps := int(sv.game.round.captures[.Alpha])
	bravo_caps := int(sv.game.round.captures[.Bravo])
	duration := 0
	if sv.ticks > g.map_started do duration = int(sv.ticks - g.map_started) / game.TICK_RATE
	g.map_results[map_number - 1] = winner
	switch winner {
	case .Alpha: g.alpha_wins += 1
	case .Bravo: g.bravo_wins += 1
	case .Draw:  g.drawn_maps += 1
	case .None:
	}
	g.maps_played += 1
	gather_series_add_map(g)
	if !gather_db_map_finished(g, sv, map_number, winner, alpha_caps, bravo_caps, duration) {
		log.errorf("gather: map %d of gather %d couldn't be saved", map_number, g.match_id)
	}
	if map_number == 1 {
		gather_start_vote(sv, 2, .Bravo)
		return
	}
	if map_number == 2 {
		if g.alpha_wins >= 2 || g.bravo_wins >= 2 {
			gather_finish_match(sv)
			return
		}
		// No team has two map wins: all six players vote on map 3 from the 15-map pool,
		// minus the two maps already played. The same one-minute vote modal is used.
		gather_start_vote(sv, 3, .None, true)
		return
	}
	// map 3 was the last one.
	gather_finish_match(sv)
}

@(private = "file")
gather_series_add_map :: proc(g: ^Gather) {
	for i in 0 ..< g.roster_count {
		slot := g.roster[i]
		dst, src := &g.series_stats[slot], &g.stats[slot]
		dst.kills += src.kills
		dst.deaths += src.deaths
		dst.assists += src.assists
		dst.damage_dealt += src.damage_dealt
		dst.damage_taken += src.damage_taken
		dst.captures += src.captures
		dst.grabs += src.grabs
		dst.returns += src.returns
		dst.drops += src.drops
		dst.throws += src.throws
		dst.headshots += src.headshots
		dst.shots_fired += src.shots_fired
		dst.shots_hit += src.shots_hit
		dst.clean_caps += src.clean_caps
		dst.carrier_kills += src.carrier_kills
		dst.covering_kills += src.covering_kills
		dst.return_value += src.return_value
		dst.flag_carry_ticks += src.flag_carry_ticks
	}
}

@(private = "file")
gather_finish_match :: proc(sv: ^Server, forced_winner: net.Gather_Side = .None, forfeit_by: net.Gather_Side = .None) {
	g := &sv.gather
	winner: net.Gather_Side
	switch {
	case forced_winner == .Alpha || forced_winner == .Bravo: winner = forced_winner
	case g.alpha_wins > g.bravo_wins:                        winner = .Alpha
	case g.bravo_wins > g.alpha_wins:                        winner = .Bravo
	case:                                                    winner = .Draw
	}
	g.final_winner = winner
	if !gather_db_finish_match(g, sv, winner) {
		log.errorf("gather: gather %d couldn't be completed", g.match_id)
	}
	for i in 0 ..< g.roster_count {
		slot := g.roster[i]
		g.series_mmr[slot] = sv.players[slot].mmr
	}
	for &pick in g.honour_pick do pick = net.GATHER_HONOUR_NONE
	for &pick in g.dishonour_pick do pick = net.GATHER_HONOUR_NONE
	g.honour_ready = {}
	g.honour_received = {}
	g.dishonour_received = {}
	g.phase = .Honour
	g.deadline = sv.ticks + u32(GATHER_HONOUR_SECONDS * game.TICK_RATE)
	g.votes = {}
	g.ff_votes = {}
	g.ffr_votes = {}
	g.vote_candidates = 0
	g.vote_team = .None
	g.vote_all = false
	g.dirty = true
	switch {
	case forfeit_by == .Alpha:
		gather_say(sv, "Gather #%d forfeited by Alpha: Bravo wins. MMR updated.", g.match_id)
	case forfeit_by == .Bravo:
		gather_say(sv, "Gather #%d forfeited by Bravo: Alpha wins. MMR updated.", g.match_id)
	case winner == .Alpha:
		gather_say(sv, "Gather #%d complete: Alpha wins %d-%d. MMR updated.", g.match_id, g.alpha_wins, g.bravo_wins)
	case winner == .Bravo:
		gather_say(sv, "Gather #%d complete: Bravo wins %d-%d. MMR updated.", g.match_id, g.alpha_wins, g.bravo_wins)
	case winner == .Draw:
		gather_say(sv, "Gather #%d complete: a draw at %d-%d. MMR updated.", g.match_id, g.alpha_wins, g.bravo_wins)
	case:
	}
	gather_say(sv, "Honour: pick one player to honour and one to dishonour before the stats screen.")
}

@(private = "file")
gather_roster_has :: proc(g: ^Gather, slot: int) -> bool {
	if slot < 0 || slot >= MAX_PLAYERS do return false
	for i in 0 ..< g.roster_count do if int(g.roster[i]) == slot do return true
	return false
}

@(private = "file")
gather_honour_ready_count :: proc(g: ^Gather) -> int {
	n := 0
	for i in 0 ..< g.roster_count do if g.honour_ready[g.roster[i]] do n += 1
	return n
}

// Whether every player who is still in the gather has finished their honour picks.
@(private = "file")
gather_honour_all_ready :: proc(sv: ^Server) -> bool {
	g := &sv.gather
	present := 0
	for i in 0 ..< g.roster_count {
		slot := g.roster[i]
		if !sv.players[slot].joined || !sv.players[slot].gather_in_match do continue
		present += 1
		if !g.honour_ready[slot] do return false
	}
	return present > 0
}

// Whether every player still in the gather has given both an honour and a dishonour.
@(private = "file")
gather_honour_all_given :: proc(sv: ^Server) -> bool {
	g := &sv.gather
	present := 0
	for i in 0 ..< g.roster_count {
		slot := g.roster[i]
		if !sv.players[slot].joined || !sv.players[slot].gather_in_match do continue
		present += 1
		if g.honour_pick[slot] == net.GATHER_HONOUR_NONE || g.dishonour_pick[slot] == net.GATHER_HONOUR_NONE do return false
	}
	return present > 0
}

// A pick from the Honour screen: one honour or dishonour target, or GATHER_HONOUR_NONE
// to clear it. Choosing the player already picked for the other category clears that
// other pick, so a voter never honours and dishonours the same soldier.
@(private = "file")
gather_honour_set :: proc(sv: ^Server, slot: game.Soldier_Id, target: u8, as_honour: bool) {
	g := &sv.gather
	if g.phase != .Honour || !g.active do return
	player := &sv.players[slot]
	if !player.joined || !player.gather_in_match || g.honour_ready[slot] do return
	if target != net.GATHER_HONOUR_NONE {
		if int(target) >= MAX_PLAYERS || int(target) == int(slot) || !gather_roster_has(g, int(target)) do return
	}
	if as_honour {
		g.honour_pick[slot] = target
		if target != net.GATHER_HONOUR_NONE && g.dishonour_pick[slot] == target do g.dishonour_pick[slot] = net.GATHER_HONOUR_NONE
	} else {
		g.dishonour_pick[slot] = target
		if target != net.GATHER_HONOUR_NONE && g.honour_pick[slot] == target do g.honour_pick[slot] = net.GATHER_HONOUR_NONE
	}
	g.dirty = true
}

@(private = "file")
gather_honour_ready_action :: proc(sv: ^Server, slot: game.Soldier_Id) {
	g := &sv.gather
	if g.phase != .Honour || !g.active do return
	player := &sv.players[slot]
	if !player.joined || !player.gather_in_match || g.honour_ready[slot] do return
	g.honour_ready[slot] = true
	g.dirty = true
}

@(private = "file")
gather_honour_award :: proc(g: ^Gather) {
	g.honour_received = {}
	g.dishonour_received = {}
	for i in 0 ..< g.roster_count {
		voter := g.roster[i]
		if pick := g.honour_pick[voter]; pick != net.GATHER_HONOUR_NONE {
			target := int(pick)
			if gather_roster_has(g, target) && target != int(voter) do g.honour_received[target] += 1
		}
		if pick := g.dishonour_pick[voter]; pick != net.GATHER_HONOUR_NONE {
			target := int(pick)
			if gather_roster_has(g, target) && target != int(voter) do g.dishonour_received[target] += 1
		}
	}
}

// The honour timer ran out, or everyone is ready: write the picks, open the stats screen
// and send the aggregated summary.
@(private = "file")
gather_finish_honour :: proc(sv: ^Server) {
	g := &sv.gather
	if g.phase != .Honour do return
	gather_honour_award(g)
	if !gather_db_save_honours(g) do log.error("gather: the honour picks couldn't be saved")
	if !gather_compute_series_ratings(sv) do log.error("gather: the player ratings couldn't be computed")
	g.phase = .Results
	g.deadline = sv.ticks + u32(GATHER_STATS_SECONDS * game.TICK_RATE)
	g.dirty = true
	gather_say(sv, "Honour saved. Gather #%d stats are on screen.", g.match_id)
	gather_broadcast_summary(sv)
}

gather_abort :: proc(sv: ^Server, why: string) {
	g := &sv.gather
	if !g.active do return
	if g.phase != .Honour && g.phase != .Results do gather_db_set_aborted(g, why)
	gather_say(sv, "Gather #%d voided: %s. No stats or MMR changed.", g.match_id, why)
	gather_reset_idle(sv)
}

// ---------------------------------------------------------------------------------
// The per-tick gather work

// Read the tick's events and rulings into this map's player stats. Called right after
// the game ticks, before the output is replaced by the next tick.
//
// Assists are kept in memory only, per map: a kill credits the most recent teammate of the
// killer (not the killer) who damaged the victim within the last five seconds. Real
// opposing-team damage is remembered per attacker and victim; self-damage, friendly fire
// and bots are ignored, and the victim's damage record is cleared on death so it can't
// assist a later kill. One assist per kill.
//
// Damage in the stats is effective damage: a raw hit can be far larger than the health
// the victim had left (M79 and LAW one-shot overkill), so a hit counts for at most the
// victim's health before it. Gameplay health and weapon damage are not changed.
gather_stat_damage :: proc(amount, health_before: f32) -> f32 {
	if amount <= 0 || health_before <= 0 do return 0
	return min(amount, health_before)
}

// The map's flag scoring state starts clean: no flag has been touched, no kill is pending,
// and nothing was dropped this tick.
@(private = "file")
gather_scoring_reset :: proc(g: ^Gather) {
	for i in 0 ..< game.MAX_THINGS {
		g.flag_clean_valid[i] = true
		g.flag_clean_owner[i] = nil
	}
	g.flag_drop_tick = {}
	g.cover_pending = {}
}

@(private = "file")
gather_flag_kind :: proc(sv: ^Server, flag: game.Thing_Id) -> (kind: game.Thing_Kind, ok: bool) {
	if int(flag) >= game.MAX_THINGS do return .None, false
	kind = sv.game.world.things[flag].kind
	ok = kind == .Alpha_Flag || kind == .Bravo_Flag
	return
}

@(private = "file")
gather_team_enemy_flag :: proc(team: res.Team) -> game.Thing_Kind {
	return .Alpha_Flag if team == .Bravo else .Bravo_Flag
}

// The teammate carrying the enemy flag right now, if any. Covering kills are credited
// only to a killer other than the carrier.
@(private = "file")
gather_team_flag_carrier :: proc(sv: ^Server, team: res.Team) -> (carrier: game.Soldier_Id, ok: bool) {
	if team != .Alpha && team != .Bravo do return
	want := gather_team_enemy_flag(team)
	for &thing in sv.game.world.things {
		if thing.kind != want do continue
		holder, held := thing.holder.?
		if !held || !gather_slot_in_match(sv, holder) do continue
		if sv.players[holder].team != team do continue
		return holder, true
	}
	return
}

// A return's worth in cap-equivalents: how much of the way from the enemy base to home
// the returned flag had come, clamped to 0..1.
@(private = "file")
gather_return_value :: proc(sv: ^Server, kind: game.Thing_Kind, pos: utils.Vec2) -> f64 {
	if sv.game.world.polymap == nil do return 0
	if kind != .Alpha_Flag && kind != .Bravo_Flag do return 0
	home := game.flag_base(sv.game.world.polymap, kind)
	other := game.flag_base(sv.game.world.polymap, .Bravo_Flag if kind == .Alpha_Flag else .Alpha_Flag)
	base_distance := f64(utils.length(other - home))
	if base_distance <= 0 do return 0
	return clamp(f64(utils.length(pos - home)) / base_distance, 0.0, 1.0)
}

// Credit pending covering kills for one team, clearing them. A flag run that ends in a
// capture credits its killers; one that is dropped, thrown or returned clears them.
@(private = "file")
gather_cover_credit :: proc(g: ^Gather, sv: ^Server, team: res.Team) {
	if team != .Alpha && team != .Bravo do return
	for i in 0 ..< g.roster_count {
		slot := g.roster[i]
		if sv.players[slot].team != team do continue
		if g.cover_pending[slot] != 0 {
			g.stats[slot].covering_kills += g.cover_pending[slot]
			g.cover_pending[slot] = 0
		}
	}
}

@(private = "file")
gather_cover_clear :: proc(g: ^Gather, sv: ^Server, team: res.Team) {
	if team != .Alpha && team != .Bravo do return
	for i in 0 ..< g.roster_count {
		slot := g.roster[i]
		if sv.players[slot].team == team do g.cover_pending[slot] = 0
	}
}

gather_observe_tick :: proc(sv: ^Server) {
	g := &sv.gather
	if g.lobby {
		public_dm_observe_tick(sv)
		return
	}
	if !g.enabled {
		if g.stats_enabled do public_dm_observe_tick(sv)
		return
	}
	if !g.active {
		if g.phase == .Idle do gather_dm_observe_tick(sv)
		return
	}
	if g.phase != .Playing do return
	out := &sv.game.output
	// Time spent carrying the enemy flag, while the round actually runs (not paused).
	if _, playing := sv.game.round.phase.(game.Playing); playing {
		for &thing in sv.game.world.things {
			if thing.kind != .Alpha_Flag && thing.kind != .Bravo_Flag do continue
			holder, held := thing.holder.?
			if !held || !gather_slot_in_match(sv, holder) do continue
			team := sv.players[holder].team
			if team == .Alpha && thing.kind == .Bravo_Flag || team == .Bravo && thing.kind == .Alpha_Flag {
				g.stats[holder].flag_carry_ticks += 1
			}
		}
	}
	g.flag_drop_tick = {}
	for event in sa.slice(&out.events) {
		#partial switch e in event {
		case game.Fired:
			if !gather_shot_weapon(e.weapon) do continue
			if gather_slot_in_match(sv, e.soldier) {
				g.stats[e.soldier].shots_fired += 1
				g.weapon_stats[e.soldier][e.weapon].shots_fired += 1
			}
		case game.Flag_Drop:
			if gather_slot_in_match(sv, e.soldier) do g.stats[e.soldier].drops += 1
			g.flag_drop_tick[e.soldier] = true
			if kind, is_flag := gather_flag_kind(sv, e.flag); is_flag {
				g.flag_clean_valid[e.flag] = false
				g.flag_clean_owner[e.flag] = nil
				gather_cover_clear(g, sv, .Bravo if kind == .Alpha_Flag else .Alpha)
			}
		}
	}
	for ruling in sa.slice(&out.rulings) {
		#partial switch r in ruling {
		case game.Damage:
			if !gather_slot_in_match(sv, r.attacker) || !gather_slot_in_match(sv, r.target) do continue
			counted := gather_stat_damage(r.amount, r.health_before)
			if counted <= 0 || r.attacker == r.target do continue
			g.stats[r.attacker].damage_dealt += f64(counted)
			g.stats[r.target].damage_taken += f64(counted)
			g.stats[r.attacker].shots_hit += 1
			g.weapon_stats[r.attacker][r.weapon].damage_dealt += f64(counted)
			g.weapon_stats[r.attacker][r.weapon].shots_hit += 1
			if r.part == GATHER_HEAD_PART {
				g.stats[r.attacker].headshots += 1
				g.weapon_stats[r.attacker][r.weapon].headshots += 1
			}
			gather_assist_damage(sv, r.attacker, r.target, counted)
		case game.Kill:
			if !gather_slot_in_match(sv, r.target) do continue
			g.stats[r.target].deaths += 1
			killer_valid := false
			if r.killer != r.target && gather_slot_in_match(sv, r.killer) {
				g.stats[r.killer].kills += 1
				g.weapon_stats[r.killer][r.weapon].kills += 1
				killer_valid = true
			}
			if killer_valid {
				gather_event_add(g, sv.players[r.killer].account_id, .Kill, r.pos)
				// Assists count together with kills on the heatmap.
				if assist, credited := gather_assist_kill(sv, r.killer, r.target); credited {
					gather_event_add(g, sv.players[assist].account_id, .Kill, r.pos)
				}
				// Kills of an enemy flag carrier and kills covering a teammate's run.
				if g.flag_drop_tick[r.target] do g.stats[r.killer].carrier_kills += 1
				killer_team := sv.players[r.killer].team
				if carrier, carried := gather_team_flag_carrier(sv, killer_team); carried && carrier != r.killer {
					g.cover_pending[r.killer] += 1
				}
			}
			gather_event_add(g, sv.players[r.target].account_id, .Death, r.pos)
			// The victim's recent damage is done with: a later death can't reuse it.
			g.recent_damage[r.target] = {}
			g.recent_damage_amount[r.target] = {}
		case game.Flag_Grab:
			if gather_slot_in_match(sv, r.soldier) {
				g.stats[r.soldier].grabs += 1
				gather_event_add(g, sv.players[r.soldier].account_id, .Grab, r.pos)
			}
			if kind, is_flag := gather_flag_kind(sv, r.flag); is_flag {
				if g.flag_clean_valid[r.flag] {
					if owner, touched := g.flag_clean_owner[r.flag].?; !touched {
						g.flag_clean_owner[r.flag] = r.soldier
					} else if owner != r.soldier {
						g.flag_clean_valid[r.flag] = false
						g.flag_clean_owner[r.flag] = nil
					}
				}
				gather_cover_clear(g, sv, .Bravo if kind == .Alpha_Flag else .Alpha)
			}
		case game.Flag_Capture:
			if gather_slot_in_match(sv, r.soldier) {
				g.stats[r.soldier].captures += 1
				gather_event_add(g, sv.players[r.soldier].account_id, .Capture, r.pos)
			}
			if _, is_flag := gather_flag_kind(sv, r.flag); is_flag {
				if g.flag_clean_valid[r.flag] {
					if owner, touched := g.flag_clean_owner[r.flag].?; touched && owner == r.soldier {
						g.stats[r.soldier].clean_caps += 1
					}
				}
				g.flag_clean_valid[r.flag] = true
				g.flag_clean_owner[r.flag] = nil
				capturer_team := sv.players[r.soldier].team
				gather_cover_credit(g, sv, capturer_team)
				gather_cover_clear(g, sv, .Bravo if capturer_team == .Alpha else .Alpha)
			}
		case game.Flag_Return:
			if returner, has := r.returner.?; has && gather_slot_in_match(sv, returner) {
				g.stats[returner].returns += 1
				if kind, is_flag := gather_flag_kind(sv, r.flag); is_flag {
					g.stats[returner].return_value += gather_return_value(sv, kind, r.pos)
				}
				gather_event_add(g, sv.players[returner].account_id, .Return, r.pos)
			}
			if kind, is_flag := gather_flag_kind(sv, r.flag); is_flag {
				g.flag_clean_valid[r.flag] = true
				g.flag_clean_owner[r.flag] = nil
				gather_cover_clear(g, sv, .Bravo if kind == .Alpha_Flag else .Alpha)
			}
		case game.Flag_Throw:
			if gather_slot_in_match(sv, r.soldier) do g.stats[r.soldier].throws += 1
			if kind, is_flag := gather_flag_kind(sv, r.flag); is_flag {
				g.flag_clean_valid[r.flag] = false
				g.flag_clean_owner[r.flag] = nil
				gather_cover_clear(g, sv, .Bravo if kind == .Alpha_Flag else .Alpha)
			}
		case game.Thing_Respawn:
			if kind, is_flag := gather_flag_kind(sv, r.thing); is_flag {
				g.flag_clean_valid[r.thing] = true
				g.flag_clean_owner[r.thing] = nil
				gather_cover_clear(g, sv, .Bravo if kind == .Alpha_Flag else .Alpha)
			}
		}
	}
}

// Remember a real, opposing-team hit for a possible assist: attacker and victim both in the
// match on Alpha or Bravo and on different teams. Bots (not in the match), self-damage and
// friendly fire leave no record.
@(private = "file")
gather_assist_damage :: proc(sv: ^Server, attacker, target: game.Soldier_Id, amount: f32) {
	g := &sv.gather
	if int(attacker) >= MAX_PLAYERS || int(target) >= MAX_PLAYERS do return
	a, t := &sv.players[attacker], &sv.players[target]
	if a.team != .Alpha && a.team != .Bravo do return
	if t.team != .Alpha && t.team != .Bravo do return
	if a.team == t.team do return
	g.damage_seq += 1
	g.recent_damage[target][attacker] = (u64(sv.ticks) << 32) | u64(g.damage_seq)
	g.recent_damage_amount[target][attacker] += amount
}

@(private = "file")
gather_event_add :: proc(g: ^Gather, account_id: i64, kind: Map_Event_Kind, pos: utils.Vec2) {
	if account_id == 0 || g.map_event_count >= GATHER_EVENT_MAX do return
	g.map_events[g.map_event_count] = {account_id = account_id, kind = kind, pos = pos}
	g.map_event_count += 1
}

// Credit a kill's assist: the most recent teammate of the killer (not the killer) who
// damaged the victim within GATHER_ASSIST_TICKS. The killer has to be a real enemy in the
// match: a suicide, a team kill or a bot's kill credits nobody. One assist per kill.
@(private = "file")
gather_assist_kill :: proc(sv: ^Server, killer, target: game.Soldier_Id) -> (assist: game.Soldier_Id, credited: bool) {
	g := &sv.gather
	if int(killer) >= MAX_PLAYERS || int(target) >= MAX_PLAYERS do return
	k, t := &sv.players[killer], &sv.players[target]
	if k.team != .Alpha && k.team != .Bravo do return
	if t.team != .Alpha && t.team != .Bravo do return
	if k.team == t.team do return
	best: game.Soldier_Id
	best_stamp: u64
	for i in 0 ..< MAX_PLAYERS {
		slot := game.Soldier_Id(i)
		if slot == killer || slot == target do continue
		if !gather_slot_in_match(sv, slot) do continue
		if sv.players[slot].team != k.team do continue
		stamp := g.recent_damage[target][slot]
		if stamp == 0 do continue
		hit_tick := u32(stamp >> 32)
		if i64(sv.ticks) - i64(hit_tick) > i64(GATHER_ASSIST_TICKS) do continue
		if g.recent_damage_amount[target][slot] < game.DEFAULT_HEALTH * GATHER_ASSIST_DAMAGE_FRACTION do continue
		if best_stamp == 0 || stamp > best_stamp {
			best_stamp = stamp
			best = slot
		}
	}
	if best_stamp != 0 {
		g.stats[best].assists += 1
		return best, true
	}
	return
}

// A public deathmatch server records every joined registered player, not an opt-in
// waiting-room deathmatch. These wrappers reuse the same per-account stats and tables.
@(private = "file")
public_dm_mode :: proc(sv: ^Server) -> bool {
	return (sv.gather.lobby || (!sv.gather.enabled && sv.gather.stats_enabled)) && sv.settings.mode == .Deathmatch
}

public_dm_round_started :: proc(sv: ^Server) {
	if !public_dm_mode(sv) do return
	gather_dm_begin_round(sv)
}

public_dm_round_finished :: proc(sv: ^Server) -> bool {
	if !public_dm_mode(sv) do return true
	return gather_dm_finalize(sv, "time")
}

@(private = "file")
public_dm_observe_tick :: proc(sv: ^Server) {
	g := &sv.gather
	if !public_dm_mode(sv) do return
	for &player in sv.players {
		if !player.joined || player.bot || player.account_id == 0 do continue
		gather_dm_add_player(g, &player)
	}
	if g.dm_player_count == 0 do return
	gather_dm_observe_tick(sv)
}

// Read the tick's events and rulings into the waiting-room deathmatch's per-account
// stats. Kills and deaths are by account; damage and shots use the same rules as gathers.
@(private = "file")
gather_dm_observe_tick :: proc(sv: ^Server) {
	g := &sv.gather
	if g.dm_player_count == 0 do return
	out := &sv.game.output
	for event in sa.slice(&out.events) {
		#partial switch e in event {
		case game.Fired:
			if !gather_shot_weapon(e.weapon) do continue
			if p := gather_dm_participant(sv, e.soldier); p != nil {
				p.shots_fired += 1
				p.weapons[e.weapon].shots_fired += 1
			}
		}
	}
	for ruling in sa.slice(&out.rulings) {
		#partial switch r in ruling {
		case game.Damage:
			attacker := gather_dm_participant(sv, r.attacker)
			target := gather_dm_participant(sv, r.target)
			if attacker == nil || target == nil do continue
			counted := gather_stat_damage(r.amount, r.health_before)
			if counted <= 0 || r.attacker == r.target do continue
			attacker.damage_dealt += f64(counted)
			target.damage_taken += f64(counted)
			attacker.shots_hit += 1
			attacker.weapons[r.weapon].damage_dealt += f64(counted)
			attacker.weapons[r.weapon].shots_hit += 1
			if r.part == GATHER_HEAD_PART {
				attacker.headshots += 1
				attacker.weapons[r.weapon].headshots += 1
			}
		case game.Kill:
			target := gather_dm_participant(sv, r.target)
			if target == nil do continue
			target.deaths += 1
			if r.killer != r.target {
				if killer := gather_dm_participant(sv, r.killer); killer != nil {
					killer.kills += 1
					killer.weapons[r.weapon].kills += 1
				}
			}
		}
	}
}

@(private = "file")
gather_shot_weapon :: proc(weapon: res.Weapon) -> bool {
	#partial switch weapon {
	case .Punch, .Knife, .Lightsaber, .Chainsaw, .Frag_Grenade, .Thrown_Knife:
		return false
	}
	return true
}

@(private = "file")
gather_slot_in_match :: proc(sv: ^Server, slot: game.Soldier_Id) -> bool {
	return int(slot) < MAX_PLAYERS && sv.players[slot].joined && sv.players[slot].gather_in_match
}

gather_tick :: proc(sv: ^Server) {
	g := &sv.gather
	if !g.enabled do return
	// Voice activity fades from the gather roster shortly after the last frame.
	for &player in sv.players {
		if !player.voice_on do continue
		if i64(sv.ticks) - i64(player.voice_last) > i64(VOICE_ACTIVE_TICKS) {
			player.voice_on = false
			g.dirty = true
		}
	}
	if g.ssm_only {
		social_poll(sv)
		ssm_tick(sv)
		return
	}
	if g.lobby {
		gather_lobby_tick(sv)
		gather_discord_queue_check(sv)
		if gather_ssm_available(g) do ssm_tick(sv)
		lobby_seconds := gather_seconds_left(g, sv.ticks)
		if g.phase == .Accept && (lobby_seconds != g.last_second || g.phase != g.last_phase) do g.dirty = true
		if g.dirty {
			gather_broadcast(sv)
			g.dirty = false
			g.last_second = lobby_seconds
			g.last_phase = g.phase
		}
		return
	}
	if g.worker do gather_worker_tick(sv)
	if g.phase == .Accept && i64(sv.ticks) >= i64(g.accept_deadline) do gather_accept_timeout(sv)
	gather_discord_queue_check(sv)
	social_poll(sv) // new social_messages rows, delivered as Chat
	if gather_ssm_available(g) do ssm_tick(sv) // legacy waiting-room SSM (the dedicated server ticks above)
	// Both waiting-room mini-games tick independently: the deathmatch keeps its own map,
	// clock and pause state whether or not SSM is also running.
	if !g.active && g.waiting_games do gather_dm_tick(sv)
	if g.active {
		switch g.phase {
		case .Idle:
		case .Accept:
		case .Vote:
			if i64(sv.ticks) >= i64(g.vote_deadline) || gather_vote_unanimous(sv) do gather_resolve_vote(sv)
		case .Playing:
			if g.map_start_hold {
				if i64(sv.ticks) >= i64(g.map_start_deadline) {
					gather_map_start_clear(sv)
					if game.round_pause(&sv.game.round, false) {
						pause_broadcast(sv, false, net.PAUSE_MAP_START, {})
					}
					sv.pause_owner = nil
					sv.pause_dm = false
					sv.pause_deadline = 0
					sv.pause_resume_deadline = 0
					sv.pause_resume_sent = 0
					g.dirty = true
				}
			}
			if !g.map_start_hold {
				if _, ended := sv.game.round.phase.(game.Ended); ended do gather_map_finished(sv)
			}
		case .Between:
			// Legacy phase kept in the wire enum; map 3 is selected by the all-six vote.
		case .Honour:
			if gather_honour_all_ready(sv) || gather_honour_all_given(sv) || i64(sv.ticks) >= i64(g.deadline) do gather_finish_honour(sv)
		case .Results:
			if i64(sv.ticks) >= i64(g.deadline) do gather_reset_idle(sv)
		}
	}
	// The countdown is part of the state, so it is sent as the second changes; anything
	// that changed the board sets dirty and is sent on the next tick.
	seconds := gather_seconds_left(g, sv.ticks)
	if g.dirty || ((g.active || g.phase == .Accept) && (seconds != g.last_second || g.phase != g.last_phase)) {
		gather_broadcast(sv)
		g.dirty = false
		g.last_second = seconds
		g.last_phase = g.phase
	}
}

@(private = "file")
gather_seconds_left :: proc(g: ^Gather, now: u32) -> int {
	deadline: u32
	#partial switch g.phase {
	case .Accept:  deadline = g.accept_deadline
	case .Vote:    deadline = g.vote_deadline
	case .Playing:
		if !g.map_start_hold do return 0
		deadline = g.map_start_deadline
	case .Between: deadline = g.deadline
	case .Honour:  deadline = g.deadline
	case .Results: deadline = g.deadline
	case:          return 0
	}
	if i64(now) >= i64(deadline) do return 0
	return int((deadline - now + game.TICK_RATE - 1) / game.TICK_RATE)
}

// ---------------------------------------------------------------------------------
// Sending the state

gather_tell_state :: proc(sv: ^Server, peer: net.Peer, slot: game.Soldier_Id) {
	m := gather_state_of(sv, slot)
	server_send_message(sv, peer, .Gather_State, net.msg_gather_state, &m)
}

@(private = "file")
gather_broadcast :: proc(sv: ^Server) {
	for &player, i in sv.players {
		if !player.joined do continue
		m := gather_state_of(sv, game.Soldier_Id(i))
		server_send_message(sv, player.peer, .Gather_State, net.msg_gather_state, &m)
	}
	gather_broadcast_party(sv)
}

// The whole gather's per-player totals, for the stats screen: every map's stats added
// up and the honour and dishonour received. Built from the six-player series snapshot,
// so it still covers a player who left after the series was decided.
@(private = "file")
gather_summary_of :: proc(sv: ^Server) -> net.Msg_Gather_Summary {
	g := &sv.gather
	m: net.Msg_Gather_Summary
	for i in 0 ..< g.roster_count {
		slot := g.roster[i]
		if g.series_accounts[slot] == 0 do continue
		e := &m.players[int(m.count)]
		e.slot = u8(slot)
		e.team = g.series_teams[slot]
		e.name = g.series_names[slot]
		e.mmr = u16(clamp(g.series_mmr[slot], 0, 65535))
		st := &g.series_stats[slot]
		e.kills = u32(max(st.kills, i64(0)))
		e.deaths = u32(max(st.deaths, i64(0)))
		e.assists = u32(max(st.assists, i64(0)))
		e.damage_dealt = u32(max(i64(st.damage_dealt + 0.5), i64(0)))
		e.damage_taken = u32(max(i64(st.damage_taken + 0.5), i64(0)))
		e.captures = u32(max(st.captures, i64(0)))
		e.flag_grabs = u32(max(st.grabs, i64(0)))
		e.flag_returns = u32(max(st.returns, i64(0)))
		e.flag_drops = u32(max(st.drops, i64(0)))
		e.flag_throws = u32(max(st.throws, i64(0)))
		e.headshots = u32(max(st.headshots, i64(0)))
		e.shots_fired = u32(max(st.shots_fired, i64(0)))
		e.shots_hit = u32(max(st.shots_hit, i64(0)))
		e.honour = g.honour_received[slot]
		e.dishonour = g.dishonour_received[slot]
		e.rounds = u8(clamp(g.maps_played, 0, 255))
		if g.rating_ready {
			e.rating = u16(clamp(g.series_rating[slot]*10 + 0.5, 0.0, 65535.0))
		}
		m.count += 1
	}
	m.mvp_slot = gather_mvp_slot(g)
	return m
}

// The series MVP: the best of the six series stat lines by
//
//   score = 100*kills + 60*assists + 300*captures + 40*flag_grabs + 60*flag_returns
//         + 0.25*damage_dealt + 25*min(damage_dealt / max(damage_taken, 1), 3) - 30*deaths
//
// Ties break by more kills, more assists, more captures, more damage dealt, fewer deaths,
// then the lower slot. A series with no recorded stats (no players, or every line all zeros
// in the formula's inputs) has no MVP: GATHER_MVP_NONE.
gather_mvp_slot :: proc(g: ^Gather) -> u8 {
	best_slot := -1
	best_score: f64
	best: Gather_Map_Stats
	any_activity := false
	for i in 0 ..< g.roster_count {
		slot := g.roster[i]
		if g.series_accounts[slot] == 0 do continue
		st := g.series_stats[slot]
		kills := f64(max(st.kills, 0))
		deaths := f64(max(st.deaths, 0))
		assists := f64(max(st.assists, 0))
		captures := f64(max(st.captures, 0))
		grabs := f64(max(st.grabs, 0))
		returns := f64(max(st.returns, 0))
		damage_dealt := max(st.damage_dealt, 0.0)
		damage_taken := max(st.damage_taken, 0.0)
		if kills != 0 || deaths != 0 || assists != 0 || captures != 0 || grabs != 0 || returns != 0 ||
		   damage_dealt != 0 || damage_taken != 0 {
			any_activity = true
		}
		score: f64
		if g.rating_ready {
			// The soldat-stats-web rating: the mean of the gather's map scores.
			score = g.series_rating[slot]
		} else {
			// Fallback for a database that couldn't be read: the old series formula.
			ratio := damage_dealt / max(damage_taken, 1.0)
			if ratio > 3.0 do ratio = 3.0
			score = 100*kills + 60*assists + 300*captures + 40*grabs + 60*returns +
				0.25*damage_dealt + 25*ratio - 30*deaths
		}
		better := false
		if best_slot < 0 {
			better = true
		} else if score > best_score {
			better = true
		} else if score == best_score {
			switch {
			case st.kills != best.kills:
				better = st.kills > best.kills
			case st.assists != best.assists:
				better = st.assists > best.assists
			case st.captures != best.captures:
				better = st.captures > best.captures
			case st.damage_dealt != best.damage_dealt:
				better = st.damage_dealt > best.damage_dealt
			case st.deaths != best.deaths:
				better = st.deaths < best.deaths
			case:
				better = int(slot) < best_slot
			}
		}
		if better {
			best_slot = int(slot)
			best_score = score
			best = st
		}
	}
	if best_slot < 0 || !any_activity do return net.GATHER_MVP_NONE
	return u8(best_slot)
}

@(private = "file")
gather_tell_summary :: proc(sv: ^Server, peer: net.Peer) {
	m := gather_summary_of(sv)
	server_send_message(sv, peer, .Gather_Summary, net.msg_gather_summary, &m)
}

@(private = "file")
gather_broadcast_summary :: proc(sv: ^Server) {
	for &player in sv.players {
		if !player.joined do continue
		m := gather_summary_of(sv)
		server_send_message(sv, player.peer, .Gather_Summary, net.msg_gather_summary, &m)
	}
}

@(private = "file")
gather_accept_name_order :: proc(sv: ^Server, g: ^Gather) -> (order: [GATHER_QUEUE_SIZE]int) {
	n := min(g.queue_count, GATHER_QUEUE_SIZE)
	for i in 0 ..< n do order[i] = i
	// A clan queue's storage order is the two teams (waiting clan first, challenger
	// second). The accept panel shows the six names sorted so it never displays which
	// three are Alpha and which are Bravo; the public queue order is join order and is
	// kept as it is.
	if g.phase == .Accept && g.queue_kind == .Clan {
		for i in 1 ..< n {
			key := order[i]
			j := i - 1
			for j >= 0 && strings.compare(
				utils.short_string_text(&sv.players[g.queue[order[j]]].name),
				utils.short_string_text(&sv.players[g.queue[key]].name),
			) > 0 {
				order[j + 1] = order[j]
				j -= 1
			}
			order[j + 1] = key
		}
	}
	return
}

@(private = "file")
gather_state_of :: proc(sv: ^Server, slot: game.Soldier_Id) -> net.Msg_Gather_State {
	g := &sv.gather
	player := &sv.players[slot]
	m: net.Msg_Gather_State
	m.phase = g.phase
	m.match_id = u32(max(g.match_id, 0))
	m.queue_count = u8(clamp(g.queue_count, 0, 255))
	m.queued = player.gather_queued
	if player.gather_in_match {
		m.my_team = gather_side_of_team(player.team)
		m.my_captain = player.gather_captain
	}
	m.alpha_wins = u8(clamp(g.alpha_wins, 0, 255))
	m.bravo_wins = u8(clamp(g.bravo_wins, 0, 255))
	m.drawn_maps = u8(clamp(g.drawn_maps, 0, 255))
	m.maps_played = u8(clamp(g.maps_played, 0, 255))
	m.map_number = u8(clamp(g.picking_map if g.phase == .Vote else g.map_number, 0, 3))
	m.map_names = g.map_names
	m.map_results = g.map_results
	m.vote_team = g.vote_team if g.phase == .Vote else .None
	if g.phase == .Vote && g.vote_all && player.gather_in_match {
		// All six vote on map 3. Give each player the side older clients check against
		// (my_team == vote_team); newer clients recognise the all-six vote by map 3.
		m.vote_team = gather_side_of_team(player.team)
	}
	m.vote_seconds = u16(clamp(gather_seconds_left(g, sv.ticks), 0, 65535))
	m.accept_ready = g.phase == .Accept && player.gather_queued && g.accept_done[slot]
	m.accept_count = 0
	if g.phase == .Accept {
		for i in 0 ..< g.queue_count {
			if g.accept_done[g.queue[i]] do m.accept_count += 1
		}
	}
	if g.phase == .Vote {
		m.candidates = g.vote_candidates
		for i in 0 ..< g.roster_count {
			roster_slot := g.roster[i]
			if !g.vote_all && gather_side_of_team(sv.players[roster_slot].team) != g.vote_team do continue
			vote := g.votes[roster_slot]
			if vote > 0 && vote <= net.GATHER_POOL_MAX {
				m.votes[vote - 1] += 1
				switch gather_side_of_team(sv.players[roster_slot].team) {
				case .Alpha: m.votes_alpha[vote - 1] += 1
				case .Bravo: m.votes_bravo[vote - 1] += 1
				case .None, .Draw:
				}
			}
		}
		if player.gather_in_match && (g.vote_all || gather_side_of_team(player.team) == g.vote_team) {
			m.my_vote = g.votes[slot]
		}
	}
	for i in 0 ..< g.roster_count {
		roster_slot := g.roster[i]
		if !sv.players[roster_slot].joined || !sv.players[roster_slot].gather_in_match do continue
		entry := &m.roster[m.roster_count]
		entry.slot = u8(roster_slot)
		entry.team = gather_side_of_team(sv.players[roster_slot].team)
		entry.name = sv.players[roster_slot].name
		entry.mmr = u16(clamp(sv.players[roster_slot].mmr, 0, 65535))
		entry.captain = sv.players[roster_slot].gather_captain
		entry.voice = sv.players[roster_slot].voice_on
		m.roster_count += 1
	}
	m.dm_joined = player.dm_joined
	m.dm_count = u8(clamp(gather_dm_count(sv), 0, 255))
	if g.phase == .Idle && (g.dm_map_count > 0 || g.lobby) do m.dm_map = sv.map_name
	m.honour_pick = net.GATHER_HONOUR_NONE
	m.dishonour_pick = net.GATHER_HONOUR_NONE
	if player.gather_in_match {
		m.honour_pick = g.honour_pick[slot]
		m.dishonour_pick = g.dishonour_pick[slot]
		m.honour_ready = g.honour_ready[slot]
	}
	m.honour_ready_count = u8(clamp(gather_honour_ready_count(g), 0, 255))
	m.queue_kind = g.queue_kind
	if g.queue_count > 0 {
		host := g.queue[0]
		if sv.players[host].joined do m.queue_host = sv.players[host].name
	}
	order := gather_accept_name_order(sv, g)
	for i in 0 ..< min(g.queue_count, net.GATHER_ROSTER_MAX) {
		queued_slot := g.queue[order[i]]
		if sv.players[queued_slot].joined {
			m.queue_names[i] = sv.players[queued_slot].name
			if g.phase == .Accept do m.queue_accepts[i] = g.accept_done[queued_slot]
		}
	}
	if g.queue_kind == .Clan do m.queue_clan = g.queue_clan
	m.queue_eligible = gather_queue_eligible(sv, slot)
	_, in_clan := social_account_clan_id(&g.db, player.account_id)
	m.can_clan_queue = in_clan
	m.can_friend_queue = social_account_has_friends(&g.db, player.account_id)
	return m
}

@(private = "file")
gather_side_of_team :: proc(team: res.Team) -> net.Gather_Side {
	switch team {
	case .Alpha: return .Alpha
	case .Bravo: return .Bravo
	case .None, .Charlie, .Delta, .Spectator: return .None
	}
	return .None
}

@(private = "file")
gather_team_string :: proc(side: net.Gather_Side) -> string {
	switch side {
	case .Alpha: return "alpha"
	case .Bravo: return "bravo"
	case .Draw:  return "draw"
	case .None:  return ""
	}
	return ""
}

// ---------------------------------------------------------------------------------
// Writing the gather to the shared database

gather_db_begin :: proc(db: ^Gather_DB) -> bool {
	return gdb_exec(db.conn, "BEGIN IMMEDIATE")
}

gather_db_commit :: proc(db: ^Gather_DB) -> bool {
	return gdb_exec(db.conn, "COMMIT")
}

gather_db_rollback :: proc(db: ^Gather_DB) {
	_ = gdb_exec(db.conn, "ROLLBACK")
}

// A live match row and its six players; the caller holds the transaction.
@(private = "file")
gather_db_start_match_row :: proc(g: ^Gather, sv: ^Server, roster: [net.GATHER_ROSTER_MAX]game.Soldier_Id, alpha_count, alpha_captain, bravo_captain: int) -> bool {
	now := i64(time.to_unix_seconds(time.now()))
	stmt := gdb_prepare(g.db.conn, "INSERT INTO matches (started_at, status) VALUES (?, 'live')") or_return
	ok := gdb_bind_i64(stmt, 1, now)
	if ok {
		_, ok = gdb_step(stmt)
	}
	gdb_finalize(stmt)
	if !ok do return false
	match_id := gdb_last_id(g.db.conn)
	for i in 0 ..< GATHER_QUEUE_SIZE {
		slot := roster[i]
		player := &sv.players[slot]
		team := "alpha" if i < alpha_count else "bravo"
		ins := gdb_prepare(g.db.conn, `
			INSERT INTO match_players (match_id, account_id, username, team, captain, mmr_before)
			VALUES (?, ?, ?, ?, ?, ?)`) or_return
		good := gdb_bind_i64(ins, 1, match_id) &&
			gdb_bind_i64(ins, 2, player.account_id) &&
			gdb_bind_text(ins, 3, utils.short_string_text(&player.name)) &&
			gdb_bind_text(ins, 4, team) &&
			gdb_bind_i64(ins, 5, 1 if i == alpha_captain || i == bravo_captain else 0) &&
			gdb_bind_i64(ins, 6, i64(player.mmr))
		if good do _, good = gdb_step(ins)
		gdb_finalize(ins)
		if !good do return false
	}
	g.match_id = match_id
	return true
}

@(private = "file")
gather_db_set_map :: proc(g: ^Gather, map_number: int, map_name: string, pick_team: net.Gather_Side, decider: bool) -> bool {
	sql: string
	switch map_number {
	case 1: sql = "UPDATE matches SET map1 = ?, pick1_team = ? WHERE id = ?"
	case 2: sql = "UPDATE matches SET map2 = ?, pick2_team = ? WHERE id = ?"
	case 3: sql = "UPDATE matches SET map3 = ?, map3_kind = ? WHERE id = ?"
	case:  return false
	}
	stmt := gdb_prepare(g.db.conn, sql) or_return
	defer gdb_finalize(stmt)
	// For map 3 the second column is map3_kind, not a team.
	second := gather_team_string(pick_team)
	if map_number == 3 do second = "decider" if decider else ""
	ok := gdb_bind_text(stmt, 1, map_name) && gdb_bind_text(stmt, 2, second) && gdb_bind_i64(stmt, 3, g.match_id)
	if ok do _, ok = gdb_step(stmt)
	return ok
}

@(private = "file")
gather_db_map_finished :: proc(g: ^Gather, sv: ^Server, map_number: int, winner: net.Gather_Side, alpha_caps, bravo_caps, duration: int) -> bool {
	if !gather_db_begin(&g.db) do return false
	ok := true
	now := i64(time.to_unix_seconds(time.now()))
	// The map.
	{
		pick_team := "random"
		if !g.map_decider[map_number - 1] do pick_team = gather_team_string(g.map_picks[map_number - 1])
		kind := "decider" if g.map_decider[map_number - 1] else "pick"
		stmt, prepared := gdb_prepare(g.db.conn, `
			INSERT INTO match_maps (match_id, map_number, map_name, pick_team, pick_kind, winner_team, alpha_caps, bravo_caps, duration_seconds, ended_at)
			VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
		if !prepared do ok = false
		if ok {
			good := gdb_bind_i64(stmt, 1, g.match_id) &&
				gdb_bind_i64(stmt, 2, i64(map_number)) &&
				gdb_bind_text(stmt, 3, utils.short_string_text(&g.map_names[map_number - 1])) &&
				gdb_bind_text(stmt, 4, pick_team) &&
				gdb_bind_text(stmt, 5, kind) &&
				gdb_bind_text(stmt, 6, gather_team_string(winner)) &&
				gdb_bind_i64(stmt, 7, i64(alpha_caps)) &&
				gdb_bind_i64(stmt, 8, i64(bravo_caps)) &&
				gdb_bind_i64(stmt, 9, i64(duration)) &&
				gdb_bind_i64(stmt, 10, now)
			if good do _, good = gdb_step(stmt)
			gdb_finalize(stmt)
			ok = ok && good
		}
	}
	// Each player's map stats.
	if ok {
		for i in 0 ..< g.roster_count {
			slot := g.roster[i]
			player := &sv.players[slot]
			st := &g.stats[slot]
			stmt, prepared := gdb_prepare(g.db.conn, `
				INSERT INTO player_map_stats (match_id, map_number, account_id, team,
					kills, deaths, assists, damage_dealt, damage_taken, captures, flag_grabs, flag_returns,
					flag_drops, flag_throws, headshots, shots_fired, shots_hit,
					clean_caps, flag_carry_seconds, carrier_kills, covering_kills, return_value)
				VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
			if !prepared { ok = false; break }
			good := gdb_bind_i64(stmt, 1, g.match_id) &&
				gdb_bind_i64(stmt, 2, i64(map_number)) &&
				gdb_bind_i64(stmt, 3, player.account_id) &&
				gdb_bind_text(stmt, 4, gather_team_string(gather_side_of_team(player.team))) &&
				gdb_bind_i64(stmt, 5, st.kills) &&
				gdb_bind_i64(stmt, 6, st.deaths) &&
				gdb_bind_i64(stmt, 7, st.assists) &&
				gdb_bind_i64(stmt, 8, i64(st.damage_dealt + 0.5)) &&
				gdb_bind_i64(stmt, 9, i64(st.damage_taken + 0.5)) &&
				gdb_bind_i64(stmt, 10, st.captures) &&
				gdb_bind_i64(stmt, 11, st.grabs) &&
				gdb_bind_i64(stmt, 12, st.returns) &&
				gdb_bind_i64(stmt, 13, st.drops) &&
				gdb_bind_i64(stmt, 14, st.throws) &&
				gdb_bind_i64(stmt, 15, st.headshots) &&
				gdb_bind_i64(stmt, 16, st.shots_fired) &&
				gdb_bind_i64(stmt, 17, st.shots_hit) &&
				gdb_bind_i64(stmt, 18, st.clean_caps) &&
				gdb_bind_i64(stmt, 19, st.flag_carry_ticks / game.TICK_RATE) &&
				gdb_bind_i64(stmt, 20, st.carrier_kills) &&
				gdb_bind_i64(stmt, 21, st.covering_kills) &&
				gdb_bind_f64(stmt, 22, st.return_value)
			if good do _, good = gdb_step(stmt)
			gdb_finalize(stmt)
			if !good { ok = false; break }
		}
	}
	// The map's heatmap events.
	if ok {
		for i in 0 ..< g.map_event_count {
			e := &g.map_events[i]
			stmt, prepared := gdb_prepare(g.db.conn, `
				INSERT INTO match_map_events (match_id, map_number, account_id, kind, x, y)
				VALUES (?, ?, ?, ?, ?, ?)`)
			if !prepared { ok = false; break }
			good := gdb_bind_i64(stmt, 1, g.match_id) &&
				gdb_bind_i64(stmt, 2, i64(map_number)) &&
				gdb_bind_i64(stmt, 3, e.account_id) &&
				gdb_bind_text(stmt, 4, gather_event_kind_name(e.kind)) &&
				gdb_bind_f64(stmt, 5, f64(e.pos.x)) &&
				gdb_bind_f64(stmt, 6, f64(e.pos.y))
			if good do _, good = gdb_step(stmt)
			gdb_finalize(stmt)
			if !good { ok = false; break }
		}
	}
	// Each player's per-weapon stats for this map.
	if ok {
		for i in 0 ..< g.roster_count {
			slot := g.roster[i]
			account_id := sv.players[slot].account_id
			for wi in 0 ..< len(res.WEAPON_STAT_NAMES) {
				weapon := res.Weapon(wi)
				w := &g.weapon_stats[slot][weapon]
				if w.shots_fired == 0 && w.shots_hit == 0 && w.damage_dealt == 0 && w.kills == 0 && w.headshots == 0 do continue
				stmt, prepared := gdb_prepare(g.db.conn, `
					INSERT INTO gather_weapon_stats (match_id, map_number, account_id, weapon,
						shots_fired, shots_hit, damage_dealt, kills, headshots)
					VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`)
				if !prepared { ok = false; break }
				good := gdb_bind_i64(stmt, 1, g.match_id) &&
					gdb_bind_i64(stmt, 2, i64(map_number)) &&
					gdb_bind_i64(stmt, 3, account_id) &&
					gdb_bind_text(stmt, 4, res.weapon_stat_name(weapon)) &&
					gdb_bind_i64(stmt, 5, w.shots_fired) &&
					gdb_bind_i64(stmt, 6, w.shots_hit) &&
					gdb_bind_i64(stmt, 7, i64(w.damage_dealt + 0.5)) &&
					gdb_bind_i64(stmt, 8, w.kills) &&
					gdb_bind_i64(stmt, 9, w.headshots)
				if good do _, good = gdb_step(stmt)
				gdb_finalize(stmt)
				if !good { ok = false; break }
			}
			if !ok do break
		}
	}
	// The series score.
	if ok {
		stmt, prepared := gdb_prepare(g.db.conn, `
			UPDATE matches SET alpha_wins = ?, bravo_wins = ?, drawn_maps = ?, maps_played = ? WHERE id = ?`)
		if !prepared { ok = false }
		if ok {
			good := gdb_bind_i64(stmt, 1, i64(g.alpha_wins)) &&
				gdb_bind_i64(stmt, 2, i64(g.bravo_wins)) &&
				gdb_bind_i64(stmt, 3, i64(g.drawn_maps)) &&
				gdb_bind_i64(stmt, 4, i64(g.maps_played)) &&
				gdb_bind_i64(stmt, 5, g.match_id)
			if good do _, good = gdb_step(stmt)
			gdb_finalize(stmt)
			ok = ok && good
		}
	}
	if ok do ok = gather_db_commit(&g.db)
	if !ok do gather_db_rollback(&g.db)
	return ok
}

@(private = "file")
gather_event_kind_name :: proc(kind: Map_Event_Kind) -> string {
	switch kind {
	case .Kill:    return "kill"
	case .Death:   return "death"
	case .Capture: return "capture"
	case .Grab:    return "grab"
	case .Return:  return "return"
	}
	return ""
}

@(private = "file")
gather_db_finish_match :: proc(g: ^Gather, sv: ^Server, winner: net.Gather_Side) -> bool {
	// TrueSkill on the six players' pre-match ratings. Each player's stored mean and
	// uncertainty move, not one shared team delta; the displayed MMR is derived from the
	// new mean. A draw uses TrueSkill's draw margin rather than half a win for both sides.
	alpha, bravo: [GATHER_QUEUE_SIZE]TrueSkill_Rating
	alpha_n, bravo_n := 0, 0
	for i in 0 ..< g.roster_count {
		slot := g.roster[i]
		player := &sv.players[slot]
		if player.team == .Alpha {
			alpha[alpha_n] = {player.mmr_mu, player.mmr_sigma}
			alpha_n += 1
		} else if player.team == .Bravo {
			bravo[bravo_n] = {player.mmr_mu, player.mmr_sigma}
			bravo_n += 1
		}
	}
	outcome: TrueSkill_Outcome = .Draw
	switch winner {
	case .Alpha: outcome = .Alpha
	case .Bravo: outcome = .Bravo
	case .None, .Draw: outcome = .Draw
	}
	if !trueskill_update(alpha[:alpha_n], bravo[:bravo_n], outcome) do return false
	if !gather_db_begin(&g.db) do return false
	ok := true
	now := i64(time.to_unix_seconds(time.now()))
	{
		stmt, prepared := gdb_prepare(g.db.conn, `
			UPDATE matches SET status = 'completed', ended_at = ?, winner_team = ?, alpha_wins = ?,
				bravo_wins = ?, drawn_maps = ?, maps_played = ? WHERE id = ?`)
		if !prepared { ok = false }
		if ok {
			good := gdb_bind_i64(stmt, 1, now) &&
				gdb_bind_text(stmt, 2, gather_team_string(winner)) &&
				gdb_bind_i64(stmt, 3, i64(g.alpha_wins)) &&
				gdb_bind_i64(stmt, 4, i64(g.bravo_wins)) &&
				gdb_bind_i64(stmt, 5, i64(g.drawn_maps)) &&
				gdb_bind_i64(stmt, 6, i64(g.maps_played)) &&
				gdb_bind_i64(stmt, 7, g.match_id)
			if good do _, good = gdb_step(stmt)
			gdb_finalize(stmt)
			ok = ok && good
		}
	}
	if ok {
		alpha_i, bravo_i := 0, 0
		for i in 0 ..< g.roster_count {
			slot := g.roster[i]
			player := &sv.players[slot]
			rating: TrueSkill_Rating
			if player.team == .Alpha {
				rating = alpha[alpha_i]
				alpha_i += 1
			} else if player.team == .Bravo {
				rating = bravo[bravo_i]
				bravo_i += 1
			} else {
				continue
			}
			new_mmr := trueskill_mmr(rating.mu)
			if new_mmr < 0 do new_mmr = 0
			upd, prepared := gdb_prepare(g.db.conn, `
				UPDATE accounts SET mmr = ?, mmr_mu = ?, mmr_sigma = ?, mmr_games = mmr_games + 1
				WHERE id = ?`)
			if !prepared { ok = false; break }
			good := gdb_bind_i64(upd, 1, i64(new_mmr)) &&
				gdb_bind_f64(upd, 2, rating.mu) &&
				gdb_bind_f64(upd, 3, rating.sigma) &&
				gdb_bind_i64(upd, 4, player.account_id)
			if good do _, good = gdb_step(upd)
			gdb_finalize(upd)
			if !good { ok = false; break }
			rated, prepared2 := gdb_prepare(g.db.conn, `UPDATE match_players SET mmr_after = ? WHERE match_id = ? AND account_id = ?`)
			if !prepared2 { ok = false; break }
			good = gdb_bind_i64(rated, 1, i64(new_mmr)) && gdb_bind_i64(rated, 2, g.match_id) && gdb_bind_i64(rated, 3, player.account_id)
			if good do _, good = gdb_step(rated)
			gdb_finalize(rated)
			if !good { ok = false; break }
			player.mmr = new_mmr
			player.mmr_mu = rating.mu
			player.mmr_sigma = rating.sigma
		}
	}
	if ok do ok = gather_db_commit(&g.db)
	if !ok do gather_db_rollback(&g.db)
	return ok
}

@(private = "file")
gather_db_set_aborted :: proc(g: ^Gather, why: string) {
	if g.db.conn == nil || g.match_id == 0 do return
	stmt, prepared := gdb_prepare(g.db.conn, `UPDATE matches SET status = 'aborted', ended_at = ? WHERE id = ? AND status = 'live'`)
	if !prepared || stmt == nil do return
	defer gdb_finalize(stmt)
	now := i64(time.to_unix_seconds(time.now()))
	if gdb_bind_i64(stmt, 1, now) && gdb_bind_i64(stmt, 2, g.match_id) {
		gdb_step(stmt)
	}
	log.infof("gather %d aborted: %s", g.match_id, why)
}

// ---------------------------------------------------------------------------------
// Writing a waiting-room deathmatch map

// Save the current DM map once. A map that never had a participant writes nothing.
@(private = "file")
gather_dm_finalize :: proc(sv: ^Server, reason: string) -> bool {
	g := &sv.gather
	if g.dm_recorded do return true
	g.dm_recorded = true
	if g.dm_player_count == 0 || g.db.conn == nil do return true
	return gather_db_record_dm(g, sv, reason)
}

@(private = "file")
gather_db_record_dm :: proc(g: ^Gather, sv: ^Server, reason: string) -> bool {
	if !gather_db_begin(&g.db) do return false
	ok := true
	now := i64(time.to_unix_seconds(time.now()))
	started := g.dm_started_at
	if started <= 0 do started = now
	duration := max(now - started, 0)
	{
		stmt, prepared := gdb_prepare(g.db.conn, `
			INSERT INTO deathmatch_rounds (map_name, started_at, ended_at, duration_seconds, reason)
			VALUES (?, ?, ?, ?, ?)`)
		if !prepared { ok = false }
		if ok {
			good := gdb_bind_text(stmt, 1, utils.short_string_text(&sv.map_name)) &&
				gdb_bind_i64(stmt, 2, started) &&
				gdb_bind_i64(stmt, 3, now) &&
				gdb_bind_i64(stmt, 4, duration) &&
				gdb_bind_text(stmt, 5, reason)
			if good do _, good = gdb_step(stmt)
			gdb_finalize(stmt)
			ok = ok && good
		}
	}
	round_id := gdb_last_id(g.db.conn)
	max_kills: i64
	if ok {
		for i in 0 ..< g.dm_player_count {
			p := &g.dm_players[i]
			if p.account_id != 0 && p.kills > max_kills do max_kills = p.kills
		}
		for i in 0 ..< g.dm_player_count {
			p := &g.dm_players[i]
			if p.account_id == 0 do continue
			stmt, prepared := gdb_prepare(g.db.conn, `
				INSERT INTO deathmatch_stats (round_id, account_id, username,
					kills, deaths, won, damage_dealt, damage_taken, headshots, shots_fired, shots_hit)
				VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
			if !prepared { ok = false; break }
			good := gdb_bind_i64(stmt, 1, round_id) &&
				gdb_bind_i64(stmt, 2, p.account_id) &&
				gdb_bind_text(stmt, 3, utils.short_string_text(&p.name)) &&
				gdb_bind_i64(stmt, 4, p.kills) &&
				gdb_bind_i64(stmt, 5, p.deaths) &&
				gdb_bind_i64(stmt, 6, 1 if max_kills > 0 && p.kills == max_kills else 0) &&
				gdb_bind_i64(stmt, 7, i64(p.damage_dealt + 0.5)) &&
				gdb_bind_i64(stmt, 8, i64(p.damage_taken + 0.5)) &&
				gdb_bind_i64(stmt, 9, p.headshots) &&
				gdb_bind_i64(stmt, 10, p.shots_fired) &&
				gdb_bind_i64(stmt, 11, p.shots_hit)
			if good do _, good = gdb_step(stmt)
			gdb_finalize(stmt)
			if !good { ok = false; break }
		}
	}
	// Each player's per-weapon stats for this round.
	if ok {
		for i in 0 ..< g.dm_player_count {
			p := &g.dm_players[i]
			if p.account_id == 0 do continue
			for wi in 0 ..< len(res.WEAPON_STAT_NAMES) {
				weapon := res.Weapon(wi)
				w := &p.weapons[weapon]
				if w.shots_fired == 0 && w.shots_hit == 0 && w.damage_dealt == 0 && w.kills == 0 && w.headshots == 0 do continue
				stmt, prepared := gdb_prepare(g.db.conn, `
					INSERT INTO deathmatch_weapon_stats (round_id, account_id, weapon,
						shots_fired, shots_hit, damage_dealt, kills, headshots)
					VALUES (?, ?, ?, ?, ?, ?, ?, ?)`)
				if !prepared { ok = false; break }
				good := gdb_bind_i64(stmt, 1, round_id) &&
					gdb_bind_i64(stmt, 2, p.account_id) &&
					gdb_bind_text(stmt, 3, res.weapon_stat_name(weapon)) &&
					gdb_bind_i64(stmt, 4, w.shots_fired) &&
					gdb_bind_i64(stmt, 5, w.shots_hit) &&
					gdb_bind_i64(stmt, 6, i64(w.damage_dealt + 0.5)) &&
					gdb_bind_i64(stmt, 7, w.kills) &&
					gdb_bind_i64(stmt, 8, w.headshots)
				if good do _, good = gdb_step(stmt)
				gdb_finalize(stmt)
				if !good { ok = false; break }
			}
			if !ok do break
		}
	}
	if ok && max_kills > 0 {
		participants: [MAX_PLAYERS]i64
		kills: [MAX_PLAYERS]i64
		count := 0
		for i in 0 ..< g.dm_player_count {
			p := &g.dm_players[i]
			if p.account_id == 0 do continue
			if count >= MAX_PLAYERS {
				ok = false
				break
			}
			participants[count] = p.account_id
			kills[count] = p.kills
			count += 1
		}
		if ok && !gather_db_update_deathmatch_ratings(g.db.conn, participants[:count], kills[:count], now) {
			ok = false
		}
	}
	if ok do ok = gather_db_commit(&g.db)
	if !ok do gather_db_rollback(&g.db)
	return ok
}

// ---------------------------------------------------------------------------------
// Writing a gather's honour picks

// One row per pick: the voter's account, the target's account and which category.
// Optional picks write nothing; the pair is unique per match by the table's primary key.
@(private = "file")
gather_db_save_honours :: proc(g: ^Gather) -> bool {
	if g.db.conn == nil || g.match_id == 0 do return false
	if !gather_db_begin(&g.db) do return false
	ok := true
	now := i64(time.to_unix_seconds(time.now()))
	for i in 0 ..< g.roster_count {
		voter := g.roster[i]
		voter_account := g.series_accounts[voter]
		if voter_account == 0 do continue
		for category in 0 ..< 2 {
			as_honour := category == 0
			pick := g.honour_pick[voter] if as_honour else g.dishonour_pick[voter]
			if pick == net.GATHER_HONOUR_NONE do continue
			target := int(pick)
			if target >= MAX_PLAYERS || target == int(voter) || !gather_roster_has(g, target) do continue
			target_account := g.series_accounts[target]
			if target_account == 0 do continue
			kind := "honour" if as_honour else "dishonour"
			stmt, prepared := gdb_prepare(g.db.conn, `
				INSERT INTO gather_honours (match_id, voter_account_id, target_account_id, kind, created_at)
				VALUES (?, ?, ?, ?, ?)`)
			if !prepared { ok = false; break }
			good := gdb_bind_i64(stmt, 1, g.match_id) &&
				gdb_bind_i64(stmt, 2, voter_account) &&
				gdb_bind_i64(stmt, 3, target_account) &&
				gdb_bind_text(stmt, 4, kind) &&
				gdb_bind_i64(stmt, 5, now)
			if good do _, good = gdb_step(stmt)
			gdb_finalize(stmt)
			if !good { ok = false; break }
		}
		if !ok do break
	}
	if ok do ok = gather_db_commit(&g.db)
	if !ok do gather_db_rollback(&g.db)
	return ok
}
