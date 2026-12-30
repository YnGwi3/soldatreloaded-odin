package server

import "base:runtime"
import "core:log"
import "core:path/filepath"
import "core:strings"
import "core:time"

import "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"
import "../../core/bots"
import "lists"

// A hosted game: the world with authority, the line everyone joins by, the players on
// it, the bots, and the rounds, ticked at TICK_RATE from whatever loop owns it. The
// dedicated server is one of these with a console around it (main.odin). The game never
// runs one: its Offline Play is the game and the bots alone.
//
// The owner calls server_pump as often as it likes with the seconds since the last
// call: the ticks owed come out one whole tick at a time, the line heard before them
// and flushed after, and a round that ends (its limit, nextmap, a vote) begins the next
// on the rotation. net_init must have been called once already.
//
// A query on the server's port (core/network/query.odin) is answered with the game
// being played: its name, map, mode, who is in it and whether it asks a password.
//
// The files, by what they do:
//
//   server.odin   this: the Server, its life and its pump
//   players.odin  the slot table: who is on the line, the join, the leaving, a placing
//   line.odin     the line each tick: what came in, the commands, the snapshots out
//   chat.odin     chat relayed, and the commands a player says with '/'
//   votes.odin    votemap and votekick
//   admin.odin    kick, ban, mute and the rest, from an admin or the console
//   flood.odin    players heard from too often
//   rounds.odin   the rotation, the round's end and the next round
//   maps.odin     the map told to a joiner, and sent to one who lacks it

// The names a Server's own fields would hide.
MAX_PLAYERS :: game.MAX_PLAYERS
Game :: game.Game
Rng :: game.Rng
Bots :: bots.Bots
Profile :: res.Bot_Profile
Slot :: game.Soldier_Id

TICK_SECONDS :: 1.0 / f64(game.TICK_RATE)
MAX_STALL :: 0.25 // seconds: a stall never turns into a burst of ticks
MAX_MAPS :: 128   // the server's list of maps, at most

// What a server is started with: its config, kept by reference so a password changed
// while it runs is read as it stands, and where the config is kept, so the bans and
// mutes are saved to it as they change.
Options :: struct {
	config:      ^res.Server_Config,
	config_path: string, // the config's file; "" to keep the bans and mutes in memory alone
	data_dir:    string, // maps/, anims/, objects/, bots/; game.DATA_DIR as a rule
	first_map:   string, // the first round's; "" for the rotation's first
	port:        u16,    // the port to listen on, over the config's; 0 for the config's
	ip:          string, // the address to listen on, over the config's; "" for the config's
	hostname:    string, // the game's name, over the config's; "" for the config's
	weapons:     res.Weapon_Table, // the weapons' numbers the game plays by: weapons.ini's over WM-v4's
	gather:      bool,   // host one gather at a time: accounts, queue, votes, Bo3 and stats
	stats:       bool,   // a public deathmatch server: authenticated accounts and saved deathmatch stats, no gather queue
	lobby:       bool,   // public deathmatch server that also owns the gather queue and redirects it to a worker
	ssm:         bool,   // host Super Soldat Mates as its own server (accounts required, no gather queue)
	waiting_games: bool, // legacy in-gather waiting deathmatch/SSM; tests and old deployments only
	deathmatch:  bool,   // host a free-for-all deathmatch, over the config
	run:         bool,   // host Run mode, over the config
	rope_run:    bool,   // host Rope Run mode, over the config and Run
	max_players: i32,    // how many players may be in the server at once, over the config; 0 for the config's
	time_limit_minutes: i32, // minutes per round, over the config; 0 for the config's
	maps:        []string, // a rotation over the config's maps
	gather_db:   string, // the shared SQLite database, gather or stats mode
	gather_worker: string, // a gather match server's public address; with -gather it waits for the lobby's assignments
	gather_lobby:  string, // where a gather match server returns players after the match
	protocol:    net.Protocol, // the wire this server speaks: NMS (current) or Mach (v0.14.0)
}

// A death asked for from outside the tick: in the chat (/kill, /brutalkill), or by an
// admin's pkill, a script's server.kill, or a run's retry. full_wave waits the whole
// respawn_max_wave on its own, without moving the wave running: /kill's and
// /brutalkill's.
Suicide_Ask :: struct {
	brutal:    bool,
	full_wave: bool,
}

// What a server script hangs on the server (server_set_hooks): it hears a line of chat
// before it is relayed and may keep it, a /command the server doesn't know, who came and
// went, every tick once it has run, the round's ending (before the next map loads, with
// why: "limit", "nextmap" or "vote") and the next round's start. Any may be nil.
Hooks :: struct {
	user:          rawptr,
	chat:          proc(user: rawptr, slot: game.Soldier_Id, text: string, team: bool) -> bool, // true: kept, not relayed
	command:       proc(user: rawptr, slot: game.Soldier_Id, text: string) -> bool,            // the text after the '/'; true: answered
	rcon:          proc(user: rawptr, text: string) -> bool,                                    // an rcon line no admin command takes; true: answered
	joined:        proc(user: rawptr, slot: game.Soldier_Id),
	left:          proc(user: rawptr, slot: game.Soldier_Id, name: string),
	ticked:        proc(user: rawptr),
	round_ending:  proc(user: rawptr, why: string),
	round_started: proc(user: rawptr),
}

Server :: struct {
	options:     Options,
	settings:    game.Game_Settings,           // what the config makes of the game's
	max_players: u8,                          // how many players may be in the server at once
	game:        ^Game,                   // large; on the heap
	link:        net.Link,
	players:     [MAX_PLAYERS]Player,
	streams:     ^[MAX_PLAYERS]net.Server_Stream, // by slot; large
	words:       net.Wire_Queue,               // the server's decisions and the shots it relays, for everyone
	round:       u16,                          // the round being played, from 1
	map_name:    net.Map_Name,                 // on which map
	map_hash:    [net.MAP_HASH_SIZE]u8,        // its .pms's, told with the map; zeros for any
	map_file:    []u8,                         // its .pms, read when a player who lacks it first asks; nil until then
	map_missing: bool,                         // tried to read it this round, and couldn't
	map_art:     [dynamic]Map_Art,             // the map's own art, offered with it (maps.odin)
	maps:        [dynamic]string,              // the server's list of maps (the original's MapsList): the rotation, or every map under data/maps
	in_turn:     bool,                         // `maps` is a rotation, played in turn; else the map plays again
	vote:        Vote,
	vote_cooldown: [MAX_PLAYERS]i32,      // ticks until each may start a vote; below 0 may
	vote_map:    net.Map_Name,                 // a map vote passed (or an admin's /map), until the round takes it
	lists:       lists.Lists,                  // the bans, the mutes and the admins
	bots:        Bots,
	profiles:    []Profile,               // what data/bots holds, for the random bots
	rng:         Rng,
	accumulator: f64,
	ticks:       u32,                          // ticks run, for the cooldowns and the flooding
	// The round's end, as the original's MapChangeCounter has it: the match ended (a
	// limit, nextmap, a vote), everyone told the map coming, the world frozen with the
	// scoreboard up while the countdown runs, then that map.
	next_round:  bool,                         // asked for (nextmap): the round ends at the end of the tick
	chosen_map:  net.Map_Name,                 // the map asked for with it (server_change_map), else the rotation's
	pending_map: net.Map_Name,                 // the map the countdown leads to
	ending_told: bool,                         // the countdown has begun and been announced
	end_why:     string,                       // "limit", "nextmap" or "vote", for the hooks; "" until known
	password:    Maybe(net.Password),          // set while running (/password, a script), over the config's until the server stops
	hooks:       Hooks,
	suicides:    [MAX_PLAYERS]Maybe(Suicide_Ask), // a death asked for in the chat (/kill, /brutalkill) or by an admin (pkill), for the next tick
	last_joined: Maybe(Slot),             // the person who joined last, for kicklast
	last_ban:    Maybe(Last_Ban),          // the ban made last, for unbanlast
	chat_hold:   bool,                     // a script hears a player's line: the server's chat held until the line has gone (chat_release)
	chat_held:   [dynamic]Held_Chat,       // and what it held, in order
	texts:       [net.Text_Place][net.TEXT_LAYERS]Maybe(Kept_Text), // a script's texts shown to everyone, for whoever joins (texts.odin)
	pause_owner: Maybe(Slot),              // the player whose !p paused the round; nil for an admin's or the waiting room's pause (pause.odin)
	pause_dm:    bool,                     // the waiting-room deathmatch paused itself for lack of a second player
	pause_used:  [MAX_PLAYERS]bool,        // this round's !p already spent, per slot
	pause_deadline: u32,                   // sv.ticks when a player's !p auto-unpauses; 0 for none
	pause_resume_deadline: u32,            // sv.ticks when a player's !up countdown unpauses; 0 for none
	pause_resume_sent: u8,                 // last resume countdown second broadcast
	gather:      Gather,                   // the gather, when started with -gather (gather.odin)
	ssm_arena:  SSM_Arena,               // the core Soldat arena SSM's fighters move in
}

// Whom the last ban named: an address, a machine, or both.
Last_Ban :: struct {
	host: u32,
	hwid: lists.Hwid,
}

// Everything up on `options`: the map loaded, the port listening, the bots in. False,
// with the reason logged, and nothing to close.
server_init :: proc(sv: ^Server, options: Options) -> bool {
	config := options.config
	// Zero and set the fields directly: Server is several MiB, and assigning a whole
	// Server literal makes that temporary on the stack (Windows test threads have a
	// 1 MiB stack).
	runtime.mem_zero(sv, size_of(Server))
	sv.options = options
	sv.rng = {u64(time.now()._nsec) | 1}
	if options.run && options.rope_run {
		log.error("-run and -rope are two different modes: choose one")
		return false
	}
	if options.ssm && (options.gather || options.stats || options.lobby || options.gather_worker != "" ||
	   options.gather_lobby != "" || options.deathmatch || options.run || options.rope_run) {
		log.error("-ssm hosts Super Soldat Mates only: don't combine it with gather, lobby, stats, deathmatch or run modes")
		return false
	}
	if options.ssm && options.protocol == .Mach {
		log.error("Super Soldat Mates needs the current NMS protocol")
		return false
	}
	if options.protocol == .Mach && (options.lobby || options.gather_worker != "") {
		log.error("a Mach server runs standalone: -lobby and -gather-worker are for the current NMS protocol")
		return false
	}
	sv.settings = settings_from(config, options.weapons)
	if options.deathmatch do sv.settings.mode = .Deathmatch
	if options.run do sv.settings.mode = .Run
	if options.rope_run do sv.settings.mode = .Rope_Run
	sv.max_players = u8(clamp(options.max_players if options.max_players > 0 else config.server.max_players, 1, game.MAX_PLAYERS))
	if options.protocol == .Mach && game.mode_is_run(sv.settings.mode) {
		log.error("Run and Rope Run need the current NMS protocol")
		return false
	}
	if game.mode_is_run(sv.settings.mode) && (options.gather || options.lobby) {
		log.error("Run and Rope Run host their own mini-game server: -gather and -lobby don't combine with them")
		return false
	}
	if options.time_limit_minutes > 0 {
		sv.settings.time_limit = options.time_limit_minutes * 60 * game.TICK_RATE
		sv.settings.deathmatch_time_limit = sv.settings.time_limit
	}
	if options.gather do gather_tune_settings(&sv.settings)
	protocol_tune_settings(&sv.settings, options.protocol)
	sv.game = new(game.Game)
	sv.streams = new([MAX_PLAYERS]net.Server_Stream)
	if !game.game_init(sv.game, sv.settings, authority = true) {
		server_destroy(sv)
		return false
	}
	maps_list(sv)
	first := options.first_map
	if sv.settings.mode == .Deathmatch && first != "" && !deathmatch_map_allowed(first) {
		log.warnf("deathmatch server: %s is not a deathmatch map; starting on the rotation instead", first)
		first = ""
	}
	if game.mode_is_run(sv.settings.mode) && first != "" && !run_map_allowed(sv, first) {
		log.warnf("run server: %s has no route for this mode; starting on the rotation instead", first)
		first = ""
	}
	if file, found := map_file_name(sv, first); found do first = file
	if first == "" do first = next_map_after(sv, "")
	if first == "" {
		log.errorf("no maps in %s/maps", options.data_dir)
		server_destroy(sv)
		return false
	}
	if !game.game_start_round(sv.game, first, seed = game.rng_next(&sv.rng)) {
		server_destroy(sv)
		return false
	}
	sv.round = 1
	utils.short_string_set(&sv.map_name, first)
	map_identify(sv)
	net.wire_queue_init(&sv.words)
	for &cooldown in sv.vote_cooldown do cooldown = -1
	sv.vote.starter = nil

	port := server_port(sv)
	ip := server_ip(sv)
	if !net.net_listen_protocol(&sv.link, ip, port, game.MAX_PLAYERS, options.protocol) {
		log.errorf("could not listen on %s%sport %d", ip, " " if ip != "" else "", port)
		server_destroy(sv)
		return false
	}
	net.net_answer_queries(&sv.link, answer_query, sv)
	lists.lists_load(&sv.lists, config, options.config_path)

	if options.gather || options.ssm {
		if !gather_init(sv) {
			server_destroy(sv)
			return false
		}
		if options.gather && options.gather_worker != "" {
			sv.gather.worker = true
			sv.gather.worker_address = options.gather_worker
			sv.gather.lobby_address = options.gather_lobby
			if !gather_worker_register(sv) {
				server_destroy(sv)
				return false
			}
		}
	} else {
		bots.bots_init(&sv.bots, {difficulty = config.bots.difficulty, chat = config.bots.chat, aimbot = config.server.aimbot_bots, miss_chance = config.server.aimbot_miss_chance}, bot_say, sv)
		sv.profiles = res.bot_profiles_load(options.data_dir)
		add_bots(sv)
		if options.lobby {
			if !gather_lobby_init(sv) {
				server_destroy(sv)
				return false
			}
			public_dm_round_started(sv)
		} else if options.stats || game.mode_is_run(sv.settings.mode) {
			if !gather_stats_init(sv) {
				server_destroy(sv)
				return false
			}
			if options.stats do public_dm_round_started(sv)
			if game.mode_is_run(sv.settings.mode) {
				if !run_rank_init(sv) {
					server_destroy(sv)
					return false
				}
			}
		}
	}

	log.infof("hosting %s on %s%sport %d, %d ticks a second", first, ip, " " if ip != "" else "", port, game.TICK_RATE)
	return true
}

server_destroy :: proc(sv: ^Server) {
	if sv.gather.enabled || sv.gather.stats_enabled do gather_destroy(sv)
	if sv.link.host != nil do net.net_close(&sv.link)
	ssm_arena_destroy(sv)
	if sv.game != nil {
		game.game_destroy(sv.game)
		free(sv.game)
	}
	free(sv.streams)
	delete(sv.map_file)
	delete(sv.chat_held)
	map_art_clear(sv)
	delete(sv.map_art)
	for name in sv.maps do delete(name)
	delete(sv.maps)
	delete(sv.profiles)
	runtime.mem_zero(sv, size_of(Server))
}

// How the game is played: the config's limits, and `weapons`, over the game's own
// settings.
@(private = "file")
settings_from :: proc(config: ^res.Server_Config, weapons: res.Weapon_Table) -> game.Game_Settings {
	s := game.DEFAULT_GAME_SETTINGS
	switch {
	case config.server.rope_run: s.mode = .Rope_Run
	case config.server.run:      s.mode = .Run
	case config.server.deathmatch: s.mode = .Deathmatch
	}
	if config.server.time_limit > 0 do s.time_limit = config.server.time_limit * 60 * game.TICK_RATE
	if config.server.deathmatch do s.deathmatch_time_limit = s.time_limit
	if config.server.capture_limit > 0 do s.capture_limit = config.server.capture_limit
	// the waves: no minimum is a wait for the wave alone; a maximum under it, none at all
	s.respawn_min_wave = max(config.server.respawn_min_wave, 0) * game.TICK_RATE
	s.respawn_max_wave = max(config.server.respawn_max_wave * game.TICK_RATE, s.respawn_min_wave)
	s.max_grenades = clamp(config.server.max_grenades, 0, 5)
	s.medikit_cooldown = max(config.server.medikit_cooldown, 0) // sv_healthcooldown: seconds, 0 for none
	s.rope = config.server.rope
	s.downroll = config.server.sv_downroll // sv_downroll
	s.guns_off = res.guns_off(config.guns)
	if !config.server.shuriken do s.guns_off += {.Shuriken}
	s.weapons = weapons
	return s
}

// `dt` seconds have passed: the line, the ticks owed, the round change if one is due,
// the flush. False if the next round's map couldn't be loaded, which ends the game.
server_pump :: proc(sv: ^Server, dt: f64) -> bool {
	sv.accumulator = min(sv.accumulator + dt, MAX_STALL)
	line_poll(sv)
	for sv.accumulator >= TICK_SECONDS {
		commands: [MAX_PLAYERS]game.Command
		names: [MAX_PLAYERS]string
		for &player, i in sv.players do names[i] = utils.short_string_text(&player.name)
		line_commands(sv, &commands)
		bots.bots_commands(&sv.bots, sv.game, &names, &commands)
		for &asked, i in sv.suicides { // a player's /kill, or an admin's pkill of anyone, bots too
			if ask, is_asked := asked.?; is_asked do game.world_ask_kill(&sv.game.world, game.Soldier_Id(i), ask.brutal, ask.full_wave)
			asked = nil
		}
		game.game_tick(sv.game, &commands)
		run_after_tick(sv)
		if sv.hooks.ticked != nil do sv.hooks.ticked(sv.hooks.user)
		bots.bots_hear(&sv.bots, sv.game)
		gather_observe_tick(sv)
		line_snapshots(sv)
		account_bans_poll(sv)
		pause_tick(sv)
		gather_tick(sv)
		sv.accumulator -= TICK_SECONDS
		if !round_change(sv) do return false
	}
	net.net_flush(&sv.link)
	return true
}

// The round ends at the end of this tick.
server_end_round :: proc(sv: ^Server) {
	sv.next_round = true
}

// The round ends at the end of this tick, and `map_name` is played next.
server_change_map :: proc(sv: ^Server, map_name: string) {
	utils.short_string_set(&sv.chosen_map, map_name)
	sv.next_round = true
}

// Paused, nothing moves and the clock stands; true if the state changed. An admin's or
// script's pause always owns the pause: it overrides a player's !p (clearing its owner) and
// clears the waiting room's hold. Every change is told to every joined player as Msg_Pause,
// with PAUSE_NO_PLAYER for the admin (pause.odin).
server_pause :: proc(sv: ^Server, paused: bool) -> bool {
	if paused {
		if server_paused(sv) {
			// An admin (or script) pause over an existing player pause takes it over.
			if sv.pause_owner != nil {
				sv.pause_owner = nil
				sv.pause_dm = false
				sv.pause_deadline = 0
				sv.pause_resume_deadline = 0
				sv.pause_resume_sent = 0
				pause_broadcast(sv, true, net.PAUSE_NO_PLAYER, {})
				return true
			}
			return false
		}
		if !game.round_pause(&sv.game.round, true) do return false
		sv.pause_owner = nil
		sv.pause_dm = false
		sv.pause_deadline = 0
		sv.pause_resume_deadline = 0
		sv.pause_resume_sent = 0
		pause_broadcast(sv, true, net.PAUSE_NO_PLAYER, {})
		return true
	}
	if !server_paused(sv) do return false
	if !game.round_pause(&sv.game.round, false) do return false
	sv.pause_owner = nil
	sv.pause_dm = false
	sv.pause_deadline = 0
	sv.pause_resume_deadline = 0
	sv.pause_resume_sent = 0
	if sv.gather.map_start_hold {
		// An admin unpause ends the gather's map-start hold early; its own timer is done.
		gather_map_start_clear(sv)
		sv.gather.dirty = true
	}
	pause_broadcast(sv, false, net.PAUSE_NO_PLAYER, {})
	return true
}

server_paused :: proc(sv: ^Server) -> bool {
	_, paused := sv.game.round.phase.(game.Paused)
	return paused
}

// A script's ears on the server; an empty Hooks takes them off.
server_set_hooks :: proc(sv: ^Server, hooks: Hooks) {
	sv.hooks = hooks
}

// The map being played.
server_map :: proc(sv: ^Server) -> string {
	return utils.short_string_text(&sv.map_name)
}

// The password a Hello must say: one set while running, else the config's as it is now;
// empty for none.
server_password :: proc(sv: ^Server) -> string {
	if set, is_set := &sv.password.?; is_set do return utils.short_string_text(set)
	return sv.options.config.server.password
}

// The password a Hello must say from now on, over the config's until the server stops;
// empty for none. Kept in memory alone: a server started again asks the config's. False
// if it is too long to keep, or has a space or a quote in it, which a player's Join page
// couldn't carry.
server_set_password :: proc(sv: ^Server, password: string) -> bool {
	if len(password) > len(net.Password{}.chars) || strings.contains_any(password, " 	\"") do return false
	set: net.Password
	utils.short_string_set(&set, password)
	sv.password = set
	return true
}

// The port it listens on: the one it was started with, else the config's.
server_port :: proc(sv: ^Server) -> u16 {
	return sv.options.port if sv.options.port != 0 else sv.options.config.server.port
}

// The address it listens on: the one it was started with, else the config's; "" for
// every one.
server_ip :: proc(sv: ^Server) -> string {
	return sv.options.ip if sv.options.ip != "" else sv.options.config.server.ip
}

// The game's name: the one it was started with, else the config's.
server_hostname :: proc(sv: ^Server) -> string {
	return sv.options.hostname if sv.options.hostname != "" else sv.options.config.server.hostname
}

// The weapons' numbers changed while the game is on: the game takes them at once, and
// everyone on is told.
server_weapons_changed :: proc(sv: ^Server, weapons: res.Weapon_Table) {
	sv.settings.weapons = weapons
	sv.game.settings.weapons = weapons
	sv.game.resources.weapons = game.weapons_make(weapons)
	tell_weapons(sv, nil)
}

// A bot on `team` (none for the emptier side), named, or one at random: its slot, or
// nothing when the server is full, no profile is known by that name, or there is none.
server_add_bot :: proc(sv: ^Server, team: res.Team, name: string = "") -> (slot: game.Soldier_Id, ok: bool) {
	profile: ^res.Bot_Profile
	if name != "" {
		for &p in sv.profiles {
			if utils.short_string_text(&p.name) == name do profile = &p
		}
		if profile == nil do log.warnf("no bot named %s in %s/bots", name, sv.options.data_dir)
	} else {
		found: bool
		profile, found = bots.profile_random(sv.profiles, &sv.rng)
		if !found do log.warnf("no bots in %s/bots", sv.options.data_dir)
	}
	if profile == nil do return
	slot = player_add_bot(sv, profile, team) or_return
	bots.bots_attach(&sv.bots, slot, profile, game.rng_next(&sv.rng))
	return slot, true
}

// The bots the config asks for, on each team.
@(private = "file")
add_bots :: proc(sv: ^Server) {
	config := sv.options.config
	for _ in 0 ..< clamp(config.bots.alpha, 0, game.MAX_PLAYERS) do server_add_bot(sv, .Alpha)
	for _ in 0 ..< clamp(config.bots.bravo, 0, game.MAX_PLAYERS) do server_add_bot(sv, .Bravo)
}

@(private = "file")
bot_say :: proc(user: rawptr, slot: game.Soldier_Id, text: string) {
	say_as((^Server)(user), slot, text)
}

// Mach's v0.14.0 wire and simulation have no rope, glide roll, shuriken or lightsaber.
// A Mach server leaves them off so an old client and this tree's client play the same.
protocol_tune_settings :: proc(settings: ^game.Game_Settings, protocol: net.Protocol) {
	if protocol != .Mach do return
	settings.rope = false
	settings.downroll = false
	settings.guns_off += {.Shuriken, .Lightsaber}
}

// What a query is told: the game being played and who is in it.
server_query_info :: proc(sv: ^Server, info: ^net.Server_Info) {
	mode: u8
	if sv.options.ssm {
		mode = net.QUERY_MODE_SSM
	} else {
		switch sv.game.settings.mode {
		case .Deathmatch: mode = net.QUERY_MODE_DEATHMATCH
		case .Run:        mode = net.QUERY_MODE_RUN
		case .Rope_Run:   mode = net.QUERY_MODE_ROPE_RUN
		case .CTF:        mode = net.QUERY_MODE_CTF
		}
	}
	info^ = {protocol = net.protocol_version(sv.options.protocol), max_players = sv.max_players, mode = mode, password = server_password(sv) != ""}
	for &player in sv.players {
		if player.bot do info.bots += 1
		else if player.joined do info.players += 1
	}
	utils.short_string_set(&info.hostname, server_hostname(sv))
	info.map_name = sv.map_name
}

@(private = "file")
answer_query :: proc(user: rawptr, info: ^net.Server_Info) {
	server_query_info((^Server)(user), info)
}

// ---------------------------------------------------------------------------------
// The maps

// Whether `name` is a deathmatch map. Deathmatch servers take no CTF map, including
// ctf_Ash, in their rotation, their vote list or their fallback when no rotation is set.
@(private = "file")
deathmatch_map_allowed :: proc(name: string) -> bool {
	for dm in GATHER_DM_MAP_POOL {
		if strings.equal_fold(name, dm) do return true
	}
	return false
}

// The server's list of maps: the config's rotation, or every map under data/maps when
// there is none; the map window pages it, a vote picks from it. A map of the rotation
// the server hasn't got is passed over, in the rotation too: it would stop the server at
// the round that came to it. A deathmatch server only takes the five deathmatch maps; a
// run server only takes maps with a route for its mode, and its own default rotation is
// the ten default CTF maps.
@(private = "file")
maps_list :: proc(sv: ^Server) {
	rotation := sv.options.maps if len(sv.options.maps) > 0 else sv.options.config.maps
	deathmatch := sv.settings.mode == .Deathmatch
	run := game.mode_is_run(sv.settings.mode)
	for name in rotation {
		if len(sv.maps) == MAX_MAPS do break
		if deathmatch && !deathmatch_map_allowed(name) {
			log.warnf("deathmatch server: %s is not a deathmatch map: passed over", name)
			continue
		}
		file, found := map_file_name(sv, name)
		if !found {
			log.warnf("the rotation's %s isn't in %s/maps: passed over", name, sv.options.data_dir)
			continue
		}
		if run && !run_map_allowed(sv, file) {
			log.warnf("run server: %s has no %s route: passed over", file, game.run_route_mode_name(sv.settings.mode))
			continue
		}
		append(&sv.maps, strings.clone(file))
	}
	if deathmatch && len(sv.maps) == 0 {
		// No rotation (or a rotation with no deathmatch maps): the five deathmatch maps.
		for name in GATHER_DM_MAP_POOL {
			if len(sv.maps) == MAX_MAPS do break
			found_any := false
			for existing in sv.maps do found_any ||= strings.equal_fold(existing, name)
			if found_any do continue
			file, found := map_file_name(sv, name)
			if found do append(&sv.maps, strings.clone(file))
		}
	}
	if run && len(sv.maps) == 0 {
		// No rotation (or one with no route maps): the ten default CTF maps that ship
		// with routes for both run modes.
		for name in RUN_DEFAULT_MAPS {
			if len(sv.maps) == MAX_MAPS do break
			file, found := map_file_name(sv, name)
			if found && run_map_allowed(sv, file) do append(&sv.maps, strings.clone(file))
		}
	}
	sv.in_turn = len(sv.maps) > 0
	if !sv.in_turn && !deathmatch && !run {
		for name in utils.list_files(utils.temp_path(sv.options.data_dir, "maps"), ".pms", context.temp_allocator) {
			if len(sv.maps) == MAX_MAPS do break
			append(&sv.maps, strings.clone(name))
		}
	}
}

// Whether the server has `name`: a .pms under data/maps, whatever its case.
map_exists :: proc(sv: ^Server, name: string) -> bool {
	_, found := map_file_name(sv, name)
	return found
}

// The map `name` as its file names it, whatever the case it was asked for in: the
// name a round loads it by. In the temp allocator.
map_file_name :: proc(sv: ^Server, name: string) -> (string, bool) {
	if name == "" || strings.contains_any(name, "/\\") do return "", false
	path, found := utils.find_file_any_case(utils.temp_path(sv.options.data_dir, "maps"), name, ".pms", context.temp_allocator)
	if !found do return "", false
	return filepath.stem(path), true
}

// Whether the server knows `name`: in its list (the original's MapsList).
map_known :: proc(sv: ^Server, name: string) -> bool {
	for known in sv.maps {
		if known == name do return true
	}
	return false
}

// The map after `current`: the rotation's next (the first after its last, or when
// `current` isn't in it), or without a rotation `current` itself; the list's first for "".
next_map_after :: proc(sv: ^Server, current: string) -> string {
	if len(sv.maps) == 0 do return current
	if !sv.in_turn && current != "" do return current
	for name, i in sv.maps {
		if name == current do return sv.maps[(i + 1) % len(sv.maps)]
	}
	return sv.maps[0]
}
