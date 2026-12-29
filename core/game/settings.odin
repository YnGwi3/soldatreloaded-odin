package game

import res "../resources"

// What is played: capture the flag with alpha and bravo, a deathmatch in which every
// soldier is on its own and the most kills at the clock wins the map, or a run race
// against the clock in which one or more runners pass a map's course in order. The two
// run modes share the ordinary simulation: Run is the normal soldier with no weapons and
// no rope, Rope_Run replaces the boots with the rope gear and has no weapons either.
// CTF is zero so a settings value made without the field is the game's existing mode.
Game_Mode :: enum u8 {
	CTF,
	Deathmatch,
	Run,
	Rope_Run,
}

// Whether the mode is one of the two run races.
mode_is_run :: proc(mode: Game_Mode) -> bool {
	return mode == .Run || mode == .Rope_Run
}

DEATHMATCH_TIME_LIMIT :: 5 * 60 * TICK_RATE

// How the game is played. A server has them from its config; a client from the server,
// as it joins. A gather server switches `mode` between its idle deathmatch and a CTF
// gather before each round; other servers keep one mode. OpenSoldat's synced server
// variables, by and large (sv_timelimit, sv_ctf_limit, sv_respawntime, sv_maxgrenades,
// sv_healthcooldown, sv_gravity, …).
Game_Settings :: struct {
	mode:             Game_Mode,
	time_limit:       i32,  // ticks
	deathmatch_time_limit: i32, // ticks; free-for-all Deathmatch's own clock (five minutes unless configured)
	capture_limit:    i32,  // captures that win a round
	respawn_time:     i32,  // ticks: sv_respawntime, which only a medikit's timeout is reckoned from, and it never runs out
	respawn_min_wave: i32,  // ticks every death waits, besides its wave (sv_respawntime_minwave)
	respawn_max_wave: i32,  // ticks a death waits at most, its wave and all (sv_respawntime_maxwave)
	max_grenades:     i32,
	guns_off:         res.Weapon_Set, // the guns no soldier is given: none, every one on
	medikit_cooldown: i32,  // seconds before a second medikit (sv_healthcooldown; a server config setting)
	kits_collide:     bool, // bullets and blasts knock kits about
	guns_collide:     bool, // and dropped guns
	rope:             bool, // the rope gear is allowed (sv_rope); off, a rope soldier's boots are jets
	downroll:         bool, // the glide roll is allowed (sv_downroll); off, the airborne Crouch + direction + Jet combo leaves the jets as they were
	gravity:          f32,  // pulling everything down, each tick
	weapons:          res.Weapon_Table, // every weapon's numbers: Soldat's own (SOLDAT_WEAPONS), or a server's
}

DEFAULT_GAME_SETTINGS :: Game_Settings {
	mode             = .CTF,
	time_limit       = 15 * 60 * TICK_RATE,
	deathmatch_time_limit = DEATHMATCH_TIME_LIMIT,
	capture_limit    = 10,
	respawn_time     = 180,
	respawn_min_wave = 120,
	respawn_max_wave = 240,
	max_grenades     = 2,
	medikit_cooldown = 2,
	rope             = false,
	downroll         = false,
	gravity          = 0.06,
	weapons          = SOLDAT_WEAPONS,
}
