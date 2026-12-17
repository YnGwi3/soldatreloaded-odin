package server

import sa "core:container/small_array"
import "core:fmt"
import "core:log"
import "core:math"
import "core:strings"
import "core:time"

import "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"

// Gathers: one 3v3 best-of-three at a time on a server started with -gather. The server
// still hosts the game (server.odin); this file is the queue, the MMR-balanced teams,
// the one-minute team map votes, the random decider, and every match, map and player
// stat written to the SQLite database the platform also serves.
//
//   Idle -> Vote (Alpha, map 1) -> Playing -> Vote (Bravo, map 2) -> Playing
//        -> 2-0: Results; else Between (random decider) -> Playing map 3 -> Results -> Idle
//
// A match is locked once the sixth player queues. A disconnect before Results voids it:
// no stats or MMR are kept. The queue reopens after Results has stood for a while.

GATHER_QUEUE_SIZE :: 6
GATHER_PICK_SECONDS :: 60
GATHER_BETWEEN_SECONDS :: 6
GATHER_RESULTS_SECONDS :: 15
GATHER_ELO_K :: 32.0

// The pool, by the .pms stems under data/maps; the same list the website shows
// (platform/internal/web/view.go) and gathers use.
@(rodata)
GATHER_MAP_POOL := [net.GATHER_POOL_MAX]string {
	"ctf_Guardian",
	"ctf_Rotten",
	"ctf_newLava",
	"ctf_Blade",
	"ctf_Spark",
	"ctf_Flash",
	"ctf_Hormone",
	"ctf_IceBeam",
	"ctf_Mint",
	"ctf_Tv",
}

Gather_Map_Stats :: struct {
	kills:        i64,
	deaths:       i64,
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
}

Gather :: struct {
	enabled:        bool,
	db:             Gather_DB,
	phase:          net.Gather_Phase,
	active:         bool, // a match is locked: queue closed until Results ends
	match_id:       i64,
	match_started:  i64,
	queue:          [GATHER_QUEUE_SIZE]game.Soldier_Id,
	queue_count:    int,
	maps:           [net.GATHER_POOL_MAX]net.Map_Name,
	map_count:      int,
	map_number:     int, // the map being played, 0 before the first
	picking_map:    int, // the map the open vote is choosing
	map_names:      [3]net.Map_Name,
	map_results:    [3]net.Gather_Side,
	map_picks:      [3]net.Gather_Side, // the team that picked it, None for the random decider
	map_decider:    [3]bool,
	maps_played:    int,
	alpha_wins:     int,
	bravo_wins:     int,
	drawn_maps:     int,
	vote_team:      net.Gather_Side,
	vote_deadline:  u32,
	vote_candidates: u16,
	votes:          [MAX_PLAYERS]u8, // pool index plus one; 0 for no vote
	map_started:    u32,
	deadline:       u32,
	decider_index:  int,
	stats:          [MAX_PLAYERS]Gather_Map_Stats,
	roster:         [net.GATHER_ROSTER_MAX]game.Soldier_Id,
	roster_count:   int,
	mmr_before:     [MAX_PLAYERS]i32,
	final_winner:   net.Gather_Side,
	rng:            game.Rng,
	dirty:          bool,
	last_second:    int,
	last_phase:     net.Gather_Phase,
}

// The gather's game rules: 10 minutes, 10 captures, respawns 3 to 5 seconds, one
// grenade at spawn, every gun available (the WM-v4 table the server was started with).
gather_tune_settings :: proc(settings: ^game.Game_Settings) {
	settings.time_limit = 10 * 60 * game.TICK_RATE
	settings.capture_limit = 10
	settings.respawn_min_wave = 3 * game.TICK_RATE
	settings.respawn_max_wave = 5 * game.TICK_RATE
	settings.max_grenades = 2 // the game's own 2 gives the 1 a soldier carries at spawn
	settings.medikit_cooldown = 2
	settings.guns_off = {}
}

gather_init :: proc(sv: ^Server) -> bool {
	g := &sv.gather
	g.enabled = true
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
	if !gather_db_abort_stale(&g.db) {
		log.error("gather: stale live matches couldn't be marked aborted")
	}
	for name in GATHER_MAP_POOL {
		file, found := map_file_name(sv, name)
		if !found {
			log.errorf("gather: the map pool's %s isn't in %s/maps", name, sv.options.data_dir)
			gather_db_close(&g.db)
			g.enabled = false
			return false
		}
		utils.short_string_set(&g.maps[g.map_count], file)
		g.map_count += 1
	}
	if !gather_start_idle_round(sv) {
		gather_db_close(&g.db)
		g.enabled = false
		return false
	}
	log.infof("gather: hosting one 3v3 at a time, account database %s, %d maps", g.db.path, g.map_count)
	return true
}

gather_destroy :: proc(sv: ^Server) {
	g := &sv.gather
	if !g.enabled do return
	if g.active && g.db.conn != nil {
		if g.phase == .Vote || g.phase == .Playing || g.phase == .Between {
			gather_db_set_aborted(g, "server stopped")
		}
	}
	gather_db_close(&g.db)
	g.enabled = false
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
	return sv.gather.enabled && sv.gather.active
}

// ---------------------------------------------------------------------------------
// Joining, queueing and leaving

gather_hello :: proc(sv: ^Server, slot: game.Soldier_Id) {
	player := &sv.players[slot]
	if player.peer == nil do return
	gather_tell_pool(sv, player.peer)
	gather_tell_state(sv, player.peer, slot)
}

gather_tell_pool :: proc(sv: ^Server, peer: net.Peer) {
	g := &sv.gather
	m := net.Msg_Gather_Pool{count = u8(g.map_count)}
	for i in 0 ..< g.map_count do m.maps[i] = g.maps[i]
	net.net_send_message(peer, .Gather_Pool, net.msg_gather_pool, &m)
}

// A message a player sent on the gather channel. Only joined, signed-in players arrive
// here (the Hello check has already refused guests).
gather_action :: proc(sv: ^Server, slot: game.Soldier_Id, e: ^net.Event) {
	if !sv.gather.enabled do return
	b := net.buffer_reader(e.data[:e.size])
	kind: net.Msg_Kind
	m: net.Msg_Gather_Action
	net.msg_kind(&b, &kind)
	net.msg_gather_action(&b, &m)
	if !net.buffer_done(&b) do return
	player := &sv.players[slot]
	if !player.joined || player.account_id == 0 do return
	switch m.action {
	case .Join_Queue:
		gather_queue_join(sv, slot)
	case .Leave_Queue:
		gather_queue_leave(sv, slot)
	case .Vote:
		gather_vote(sv, slot, m.map_index)
	}
}

gather_queue_join :: proc(sv: ^Server, slot: game.Soldier_Id) {
	g := &sv.gather
	player := &sv.players[slot]
	if player.gather_queued || player.gather_in_match do return
	if g.active || g.phase != .Idle {
		tell(sv, slot, "A gather is already in progress. The queue opens when it finishes.")
		return
	}
	if g.queue_count >= GATHER_QUEUE_SIZE do return
	g.queue[g.queue_count] = slot
	g.queue_count += 1
	player.gather_queued = true
	g.dirty = true
	if g.queue_count == GATHER_QUEUE_SIZE do gather_start_match(sv)
}

gather_queue_leave :: proc(sv: ^Server, slot: game.Soldier_Id) {
	g := &sv.gather
	if !sv.players[slot].gather_queued do return
	gather_queue_remove(sv, slot)
	g.dirty = true
}

@(private = "file")
gather_queue_remove :: proc(sv: ^Server, slot: game.Soldier_Id) {
	g := &sv.gather
	for i in 0 ..< g.queue_count {
		if g.queue[i] != slot do continue
		for j in i ..< g.queue_count - 1 do g.queue[j] = g.queue[j + 1]
		g.queue_count -= 1
		break
	}
	if slot < MAX_PLAYERS do sv.players[slot].gather_queued = false
}

// A player gone before the match is voided; one gone after Results doesn't matter.
gather_player_left :: proc(sv: ^Server, slot: game.Soldier_Id) {
	g := &sv.gather
	if !g.enabled do return
	player := &sv.players[slot]
	if player.gather_queued {
		gather_queue_remove(sv, slot)
		g.dirty = true
	}
	if g.active && player.gather_in_match && (g.phase == .Vote || g.phase == .Playing || g.phase == .Between) {
		gather_abort(sv, "a player left before the gather finished")
	}
}

// ---------------------------------------------------------------------------------
// Starting a gather and balancing the teams

gather_start_match :: proc(sv: ^Server) {
	g := &sv.gather
	if g.queue_count != GATHER_QUEUE_SIZE || g.active do return
	slots := g.queue
	// Load the account's current MMR; the player's session carried a value that may be
	// from before this server started.
	for i in 0 ..< GATHER_QUEUE_SIZE {
		slot := slots[i]
		if !player_present(&sv.players[slot]) {
			gather_queue_remove(sv, slot)
			g.dirty = true
			return
		}
	}
	alpha_mask := gather_balance(slots, &sv.players)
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
	// Captains: the highest MMR on each team, the lower queue order breaking a tie.
	alpha_captain, bravo_captain := -1, -1
	for i in 0 ..< GATHER_QUEUE_SIZE {
		slot := roster[i]
		team := net.Gather_Side.Alpha if i < alpha_count else .Bravo
		captain := &alpha_captain if team == .Alpha else &bravo_captain
		if captain^ < 0 || sv.players[slot].mmr > sv.players[roster[captain^]].mmr do captain^ = i
	}
	// Mark the six before the database is touched; on failure this is undone below.
	begin_ok := gather_db_begin(&g.db)
	if begin_ok {
		begin_ok = gather_db_start_match_row(g, sv, roster, alpha_count, alpha_captain, bravo_captain)
		if begin_ok do begin_ok = gather_db_commit(&g.db)
	}
	if !begin_ok {
		gather_db_rollback(&g.db)
		gather_say(sv, "The gather couldn't be saved; the queue stays open.")
		return
	}
	g.roster = roster
	g.roster_count = GATHER_QUEUE_SIZE
	g.active = true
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
		g.stats[slot] = {}
	}
	// Clear the queue (its six are now the roster; no one else could join while active).
	g.queue_count = 0
	// Alpha opens the voting.
	g.phase = .Vote
	g.vote_team = .Alpha
	g.vote_candidates = (u16(1) << uint(net.GATHER_POOL_MAX)) - 1
	g.vote_deadline = sv.ticks + u32(GATHER_PICK_SECONDS * game.TICK_RATE)
	g.votes = {}
	g.dirty = true
	gather_say(sv, "Gather #%d formed. Alpha opens the map vote for map 1.", g.match_id)
	gather_say_team(sv, .Alpha, "Alpha")
	gather_say_team(sv, .Bravo, "Bravo")
	gather_say(sv, "Alpha has %d seconds to vote on map 1.", GATHER_PICK_SECONDS)
}

// The split of three and three with the smallest MMR-sum difference. Bit i set means
// slot i of the six goes to Alpha; the lowest such mask wins, so equal teams are stable.
@(private = "file")
gather_balance :: proc(slots: [GATHER_QUEUE_SIZE]game.Soldier_Id, players: ^[MAX_PLAYERS]Player) -> u32 {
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

@(private = "file")
gather_say :: proc(sv: ^Server, format: string, args: ..any) {
	server_say_kind(sv, .Game, {}, fmt.tprintf(format, ..args))
}

// ---------------------------------------------------------------------------------
// The map votes

gather_vote :: proc(sv: ^Server, slot: game.Soldier_Id, map_index: u8) {
	g := &sv.gather
	player := &sv.players[slot]
	if !g.active || g.phase != .Vote || !player.gather_in_match do return
	if gather_side_of_team(player.team) != g.vote_team do return
	if int(map_index) >= net.GATHER_POOL_MAX || g.vote_candidates & (u16(1) << uint(map_index)) == 0 do return
	g.votes[slot] = map_index + 1
	g.dirty = true
}

@(private = "file")
gather_start_vote :: proc(sv: ^Server, map_number: int, team: net.Gather_Side) {
	g := &sv.gather
	g.phase = .Vote
	g.picking_map = map_number
	g.vote_team = team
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
	if team == .Alpha {
		gather_say(sv, "Alpha has %d seconds to vote on map %d.", GATHER_PICK_SECONDS, map_number)
	} else {
		gather_say(sv, "Bravo has %d seconds to vote on map %d.", GATHER_PICK_SECONDS, map_number)
	}
}

@(private = "file")
gather_resolve_vote :: proc(sv: ^Server) {
	g := &sv.gather
	counts: [net.GATHER_POOL_MAX]u8
	for i in 0 ..< g.roster_count {
		slot := g.roster[i]
		if gather_side_of_team(sv.players[slot].team) != g.vote_team do continue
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
	name := utils.short_string_text(&g.maps[chosen])
	if g.picking_map == 1 {
		gather_say(sv, "Alpha picked %s for map 1.", name)
	} else {
		gather_say(sv, "Bravo picked %s for map 2.", name)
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
	g.votes = {}
	g.vote_candidates = 0
	g.stats = {}
	g.map_started = sv.ticks
	g.dirty = true
	if !gather_db_set_map(g, map_number, utils.short_string_text(&g.map_names[map_number - 1]), pick_team, decider) {
		log.error("gather: the map couldn't be recorded")
	}
	sv.next_round = false
	sv.ending_told = false
	sv.chosen_map = {}
	sv.pending_map = {}
	if !round_start(sv, utils.short_string_text(&g.map_names[map_number - 1])) {
		log.errorf("gather: %s couldn't be started", utils.short_string_text(&g.map_names[map_number - 1]))
		gather_abort(sv, "the next map couldn't be loaded")
	}
}

@(private = "file")
gather_start_idle_round :: proc(sv: ^Server) -> bool {
	g := &sv.gather
	if g.map_count == 0 do return false
	sv.next_round = false
	sv.ending_told = false
	sv.chosen_map = {}
	sv.pending_map = {}
	if !round_start(sv, utils.short_string_text(&g.maps[0])) do return false
	game.round_pause(&sv.game.round, true)
	return true
}

@(private = "file")
gather_reset_idle :: proc(sv: ^Server) {
	g := &sv.gather
	for &player, i in sv.players {
		if !player.joined do continue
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
	g.match_id = 0
	g.match_started = 0
	g.queue_count = 0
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
	g.vote_candidates = 0
	g.vote_team = .None
	g.final_winner = .None
	g.stats = {}
	g.dirty = true
	if !gather_start_idle_round(sv) do log.error("gather: the idle map couldn't be loaded")
}

// The round ended: write this map and its players, then either open the Bravo vote,
// draw the decider or finish the series.
@(private = "file")
gather_map_finished :: proc(sv: ^Server) {
	g := &sv.gather
	if !g.active || g.phase != .Playing do return
	map_number := g.map_number
	if map_number < 1 || map_number > 3 do return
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
		// A random decider among the maps neither side picked.
		choices: [net.GATHER_POOL_MAX]int
		count := 0
		for i in 0 ..< g.map_count {
			taken := false
			for m in 0 ..< 2 do if utils.short_string_text(&g.map_names[m]) == utils.short_string_text(&g.maps[i]) do taken = true
			if !taken {
				choices[count] = i
				count += 1
			}
		}
		if count == 0 {
			gather_finish_match(sv)
			return
		}
		g.decider_index = choices[game.rng_below(&g.rng, count)]
		utils.short_string_set(&g.map_names[2], utils.short_string_text(&g.maps[g.decider_index]))
		g.map_picks[2] = .None
		g.map_decider[2] = true
		g.map_number = 3
		g.phase = .Between
		g.deadline = sv.ticks + u32(GATHER_BETWEEN_SECONDS * game.TICK_RATE)
		g.dirty = true
		if !gather_db_set_map(g, 3, utils.short_string_text(&g.map_names[2]), .None, true) {
			log.error("gather: the decider couldn't be recorded")
		}
		gather_say(sv, "Series tied at %d-%d. Decider (random, unpicked): %s.", g.alpha_wins, g.bravo_wins, utils.short_string_text(&g.map_names[2]))
		return
	}
	// map 3 was the last one.
	gather_finish_match(sv)
}

@(private = "file")
gather_finish_match :: proc(sv: ^Server) {
	g := &sv.gather
	winner: net.Gather_Side
	switch {
	case g.alpha_wins > g.bravo_wins: winner = .Alpha
	case g.bravo_wins > g.alpha_wins: winner = .Bravo
	case:                             winner = .Draw
	}
	g.final_winner = winner
	if !gather_db_finish_match(g, sv, winner) {
		log.errorf("gather: gather %d couldn't be completed", g.match_id)
	}
	g.phase = .Results
	g.deadline = sv.ticks + u32(GATHER_RESULTS_SECONDS * game.TICK_RATE)
	g.votes = {}
	g.vote_candidates = 0
	g.vote_team = .None
	g.dirty = true
	switch winner {
	case .Alpha:
		gather_say(sv, "Gather #%d complete: Alpha wins %d-%d. MMR updated.", g.match_id, g.alpha_wins, g.bravo_wins)
	case .Bravo:
		gather_say(sv, "Gather #%d complete: Bravo wins %d-%d. MMR updated.", g.match_id, g.alpha_wins, g.bravo_wins)
	case .Draw:
		gather_say(sv, "Gather #%d complete: a draw at %d-%d. MMR updated.", g.match_id, g.alpha_wins, g.bravo_wins)
	case .None:
	}
}

gather_abort :: proc(sv: ^Server, why: string) {
	g := &sv.gather
	if !g.active do return
	if g.phase != .Results do gather_db_set_aborted(g, why)
	gather_say(sv, "Gather #%d voided: %s. No stats or MMR changed.", g.match_id, why)
	gather_reset_idle(sv)
}

// ---------------------------------------------------------------------------------
// The per-tick gather work

// Read the tick's events and rulings into this map's player stats. Called right after
// the game ticks, before the output is replaced by the next tick.
gather_observe_tick :: proc(sv: ^Server) {
	g := &sv.gather
	if !g.enabled || !g.active || g.phase != .Playing do return
	out := &sv.game.output
	for event in sa.slice(&out.events) {
		#partial switch e in event {
		case game.Fired:
			if !gather_shot_weapon(e.weapon) do continue
			if gather_slot_in_match(sv, e.soldier) do g.stats[e.soldier].shots_fired += 1
		case game.Flag_Drop:
			if gather_slot_in_match(sv, e.soldier) do g.stats[e.soldier].drops += 1
		}
	}
	for ruling in sa.slice(&out.rulings) {
		#partial switch r in ruling {
		case game.Damage:
			if !gather_slot_in_match(sv, r.attacker) || !gather_slot_in_match(sv, r.target) do continue
			if r.amount <= 0 || r.health_before <= 0 || r.attacker == r.target do continue
			g.stats[r.attacker].damage_dealt += f64(r.amount)
			g.stats[r.target].damage_taken += f64(r.amount)
			g.stats[r.attacker].shots_hit += 1
		case game.Kill:
			if !gather_slot_in_match(sv, r.target) do continue
			g.stats[r.target].deaths += 1
			if r.killer != r.target && gather_slot_in_match(sv, r.killer) {
				g.stats[r.killer].kills += 1
				if r.part == 0 do g.stats[r.killer].headshots += 1
			}
		case game.Flag_Grab:
			if gather_slot_in_match(sv, r.soldier) do g.stats[r.soldier].grabs += 1
		case game.Flag_Capture:
			if gather_slot_in_match(sv, r.soldier) do g.stats[r.soldier].captures += 1
		case game.Flag_Return:
			if returner, has := r.returner.?; has && gather_slot_in_match(sv, returner) {
				g.stats[returner].returns += 1
			}
		case game.Flag_Throw:
			if gather_slot_in_match(sv, r.soldier) do g.stats[r.soldier].throws += 1
		}
	}
}

@(private = "file")
gather_shot_weapon :: proc(weapon: res.Weapon) -> bool {
	#partial switch weapon {
	case .Punch, .Knife, .Chainsaw, .Frag_Grenade, .Thrown_Knife:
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
	if g.active {
		switch g.phase {
		case .Idle:
		case .Vote:
			if i64(sv.ticks) >= i64(g.vote_deadline) do gather_resolve_vote(sv)
		case .Playing:
			if _, ended := sv.game.round.phase.(game.Ended); ended do gather_map_finished(sv)
		case .Between:
			if i64(sv.ticks) >= i64(g.deadline) {
				gather_begin_map(sv, g.decider_index, 3, .None, true)
			}
		case .Results:
			if i64(sv.ticks) >= i64(g.deadline) do gather_reset_idle(sv)
		}
	}
	// The countdown is part of the state, so it is sent as the second changes; anything
	// that changed the board sets dirty and is sent on the next tick.
	seconds := gather_seconds_left(g, sv.ticks)
	if g.dirty || (g.active && (seconds != g.last_second || g.phase != g.last_phase)) {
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
	case .Vote:    deadline = g.vote_deadline
	case .Between: deadline = g.deadline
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
	net.net_send_message(peer, .Gather_State, net.msg_gather_state, &m)
}

@(private = "file")
gather_broadcast :: proc(sv: ^Server) {
	buf: [net.MTU]u8
	for &player, i in sv.players {
		if !player.joined do continue
		m := gather_state_of(sv, game.Soldier_Id(i))
		bytes := net.build(buf[:], .Gather_State, net.msg_gather_state, &m)
		if bytes != nil do net.net_send(player.peer, .Gather_State, bytes)
	}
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
	m.vote_seconds = u16(clamp(gather_seconds_left(g, sv.ticks), 0, 65535))
	if g.phase == .Vote {
		m.candidates = g.vote_candidates
		for i in 0 ..< g.roster_count {
			roster_slot := g.roster[i]
			if gather_side_of_team(sv.players[roster_slot].team) != g.vote_team do continue
			vote := g.votes[roster_slot]
			if vote > 0 && vote <= net.GATHER_POOL_MAX {
				m.votes[vote - 1] += 1
			}
		}
		if player.gather_in_match && gather_side_of_team(player.team) == g.vote_team {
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
		m.roster_count += 1
	}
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

@(private = "file")
gather_db_begin :: proc(db: ^Gather_DB) -> bool {
	return gdb_exec(db.conn, "BEGIN IMMEDIATE")
}

@(private = "file")
gather_db_commit :: proc(db: ^Gather_DB) -> bool {
	return gdb_exec(db.conn, "COMMIT")
}

@(private = "file")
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
					kills, deaths, damage_dealt, damage_taken, captures, flag_grabs, flag_returns,
					flag_drops, flag_throws, headshots, shots_fired, shots_hit)
				VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
			if !prepared { ok = false; break }
			good := gdb_bind_i64(stmt, 1, g.match_id) &&
				gdb_bind_i64(stmt, 2, i64(map_number)) &&
				gdb_bind_i64(stmt, 3, player.account_id) &&
				gdb_bind_text(stmt, 4, gather_team_string(gather_side_of_team(player.team))) &&
				gdb_bind_i64(stmt, 5, st.kills) &&
				gdb_bind_i64(stmt, 6, st.deaths) &&
				gdb_bind_i64(stmt, 7, i64(st.damage_dealt + 0.5)) &&
				gdb_bind_i64(stmt, 8, i64(st.damage_taken + 0.5)) &&
				gdb_bind_i64(stmt, 9, st.captures) &&
				gdb_bind_i64(stmt, 10, st.grabs) &&
				gdb_bind_i64(stmt, 11, st.returns) &&
				gdb_bind_i64(stmt, 12, st.drops) &&
				gdb_bind_i64(stmt, 13, st.throws) &&
				gdb_bind_i64(stmt, 14, st.headshots) &&
				gdb_bind_i64(stmt, 15, st.shots_fired) &&
				gdb_bind_i64(stmt, 16, st.shots_hit)
			if good do _, good = gdb_step(stmt)
			gdb_finalize(stmt)
			if !good { ok = false; break }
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
gather_db_finish_match :: proc(g: ^Gather, sv: ^Server, winner: net.Gather_Side) -> bool {
	// Elo on the six players' pre-match MMR: the team average decides the expectation,
	// the match result is 1, 0.5 or 0, and every player on a side moves by the same K.
	alpha_sum, bravo_sum: f64
	alpha_n, bravo_n := 0, 0
	for i in 0 ..< g.roster_count {
		slot := g.roster[i]
		if sv.players[slot].team == .Alpha {
			alpha_sum += f64(g.mmr_before[slot])
			alpha_n += 1
		} else if sv.players[slot].team == .Bravo {
			bravo_sum += f64(g.mmr_before[slot])
			bravo_n += 1
		}
	}
	avg_alpha, avg_bravo := 0.0, 0.0
	if alpha_n > 0 do avg_alpha = alpha_sum / f64(alpha_n)
	if bravo_n > 0 do avg_bravo = bravo_sum / f64(bravo_n)
	expected := 1.0 / (1.0 + math.pow(10.0, (avg_bravo - avg_alpha) / 400.0))
	actual := 0.5
	switch winner {
	case .Alpha: actual = 1.0
	case .Bravo: actual = 0.0
	case .None, .Draw: actual = 0.5
	}
	delta := GATHER_ELO_K * (actual - expected)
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
		for i in 0 ..< g.roster_count {
			slot := g.roster[i]
			player := &sv.players[slot]
			new_mmr := i32(math.round(f64(g.mmr_before[slot]) + delta))
			if player.team == .Bravo do new_mmr = i32(math.round(f64(g.mmr_before[slot]) - delta))
			if new_mmr < 0 do new_mmr = 0
			upd, prepared := gdb_prepare(g.db.conn, `UPDATE accounts SET mmr = ?, mmr_games = mmr_games + 1 WHERE id = ?`)
			if !prepared { ok = false; break }
			good := gdb_bind_i64(upd, 1, i64(new_mmr)) && gdb_bind_i64(upd, 2, player.account_id)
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
