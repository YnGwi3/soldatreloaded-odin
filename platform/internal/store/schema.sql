-- Soldat Reloaded's gather database.
--
-- The Go platform owns accounts and sessions; the Odin gather server writes matches,
-- maps and stats. Both programs open the same SQLite file, so every statement here is
-- kept compatible with the raw SQLite API the server links (apps/server/sqlite.odin).
-- Times are Unix seconds.

PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS accounts (
	id            INTEGER PRIMARY KEY AUTOINCREMENT,
	username      TEXT NOT NULL COLLATE NOCASE UNIQUE,
	password_hash TEXT NOT NULL,
	created_at    INTEGER NOT NULL,
	mmr           INTEGER NOT NULL DEFAULT 1000,
	mmr_games     INTEGER NOT NULL DEFAULT 0,
	mmr_mu        REAL NOT NULL DEFAULT 25.0,
	mmr_sigma     REAL NOT NULL DEFAULT 8.333333333333334,
	last_seen_at  INTEGER NOT NULL DEFAULT 0,
	banned_at     INTEGER NOT NULL DEFAULT 0, -- when an admin banned it from playing; 0 means active
	ban_reason    TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS sessions (
	token_hash BLOB PRIMARY KEY,
	account_id INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
	created_at INTEGER NOT NULL,
	expires_at INTEGER NOT NULL,
	user_agent TEXT NOT NULL DEFAULT ''
);

CREATE INDEX IF NOT EXISTS sessions_account ON sessions(account_id);
CREATE INDEX IF NOT EXISTS sessions_expires ON sessions(expires_at);

-- The website admin panel's own sessions, separate from player accounts. password_tag
-- binds a session to the configured admin password hash: changing that password
-- invalidates every old admin session even before its expiry.
CREATE TABLE IF NOT EXISTS admin_sessions (
	token_hash   BLOB PRIMARY KEY,
	password_tag BLOB NOT NULL,
	created_at   INTEGER NOT NULL,
	expires_at   INTEGER NOT NULL,
	user_agent   TEXT NOT NULL DEFAULT ''
);

CREATE INDEX IF NOT EXISTS admin_sessions_expires ON admin_sessions(expires_at);

-- One row per gather. The server writes a live row when the six players are locked in
-- and completes it once the best-of-three is decided. A server restart marks stale live
-- rows aborted; only completed matches count toward profiles and MMR.
CREATE TABLE IF NOT EXISTS matches (
	id             INTEGER PRIMARY KEY AUTOINCREMENT,
	started_at     INTEGER NOT NULL,
	ended_at       INTEGER,
	status         TEXT NOT NULL DEFAULT 'live' CHECK (status IN ('live', 'completed', 'aborted')),
	alpha_wins     INTEGER NOT NULL DEFAULT 0,
	bravo_wins     INTEGER NOT NULL DEFAULT 0,
	drawn_maps     INTEGER NOT NULL DEFAULT 0,
	maps_played    INTEGER NOT NULL DEFAULT 0,
	winner_team    TEXT CHECK (winner_team IN ('alpha', 'bravo', 'draw')),
	map1           TEXT NOT NULL DEFAULT '',
	map2           TEXT NOT NULL DEFAULT '',
	map3           TEXT NOT NULL DEFAULT '',
	pick1_team     TEXT NOT NULL DEFAULT '' CHECK (pick1_team IN ('', 'alpha', 'bravo')),
	pick2_team     TEXT NOT NULL DEFAULT '' CHECK (pick2_team IN ('', 'alpha', 'bravo')),
	map3_kind      TEXT NOT NULL DEFAULT '' CHECK (map3_kind IN ('', 'decider'))
);

CREATE INDEX IF NOT EXISTS matches_started ON matches(started_at DESC);
CREATE INDEX IF NOT EXISTS matches_status ON matches(status);

CREATE TABLE IF NOT EXISTS match_players (
	match_id   INTEGER NOT NULL REFERENCES matches(id) ON DELETE CASCADE,
	account_id INTEGER NOT NULL REFERENCES accounts(id),
	username   TEXT NOT NULL,
	team       TEXT NOT NULL CHECK (team IN ('alpha', 'bravo')),
	captain    INTEGER NOT NULL DEFAULT 0,
	mmr_before INTEGER NOT NULL,
	mmr_after  INTEGER,
	PRIMARY KEY (match_id, account_id)
);

CREATE INDEX IF NOT EXISTS match_players_account ON match_players(account_id, match_id);

CREATE TABLE IF NOT EXISTS match_maps (
	match_id        INTEGER NOT NULL REFERENCES matches(id) ON DELETE CASCADE,
	map_number      INTEGER NOT NULL CHECK (map_number BETWEEN 1 AND 3),
	map_name        TEXT NOT NULL,
	pick_team       TEXT NOT NULL DEFAULT '' CHECK (pick_team IN ('', 'alpha', 'bravo', 'random')),
	pick_kind       TEXT NOT NULL DEFAULT 'pick' CHECK (pick_kind IN ('pick', 'decider')),
	winner_team     TEXT CHECK (winner_team IN ('alpha', 'bravo', 'draw')),
	alpha_caps      INTEGER NOT NULL DEFAULT 0,
	bravo_caps      INTEGER NOT NULL DEFAULT 0,
	duration_seconds INTEGER NOT NULL DEFAULT 0,
	ended_at        INTEGER NOT NULL,
	PRIMARY KEY (match_id, map_number)
);

CREATE INDEX IF NOT EXISTS match_maps_map ON match_maps(map_name, map_number);

CREATE TABLE IF NOT EXISTS player_map_stats (
	match_id      INTEGER NOT NULL,
	map_number    INTEGER NOT NULL,
	account_id    INTEGER NOT NULL REFERENCES accounts(id),
	team          TEXT NOT NULL CHECK (team IN ('alpha', 'bravo')),
	kills         INTEGER NOT NULL DEFAULT 0,
	deaths        INTEGER NOT NULL DEFAULT 0,
	assists       INTEGER NOT NULL DEFAULT 0,
	damage_dealt  INTEGER NOT NULL DEFAULT 0,
	damage_taken  INTEGER NOT NULL DEFAULT 0,
	captures      INTEGER NOT NULL DEFAULT 0,
	flag_grabs    INTEGER NOT NULL DEFAULT 0,
	flag_returns  INTEGER NOT NULL DEFAULT 0,
	flag_drops    INTEGER NOT NULL DEFAULT 0,
	flag_throws   INTEGER NOT NULL DEFAULT 0,
	headshots     INTEGER NOT NULL DEFAULT 0,
	shots_fired   INTEGER NOT NULL DEFAULT 0,
	shots_hit     INTEGER NOT NULL DEFAULT 0,
	clean_caps    INTEGER NOT NULL DEFAULT 0,
	flag_carry_seconds INTEGER NOT NULL DEFAULT 0,
	carrier_kills INTEGER NOT NULL DEFAULT 0,
	covering_kills INTEGER NOT NULL DEFAULT 0,
	return_value  REAL NOT NULL DEFAULT 0,
	PRIMARY KEY (match_id, map_number, account_id),
	FOREIGN KEY (match_id, map_number) REFERENCES match_maps(match_id, map_number) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS player_map_stats_account ON player_map_stats(account_id);

-- Per-weapon stats for each player and gather map: one row per weapon used, written with the map.
CREATE TABLE IF NOT EXISTS gather_weapon_stats (
	match_id      INTEGER NOT NULL,
	map_number    INTEGER NOT NULL,
	account_id    INTEGER NOT NULL REFERENCES accounts(id),
	weapon        TEXT NOT NULL,
	shots_fired   INTEGER NOT NULL DEFAULT 0,
	shots_hit     INTEGER NOT NULL DEFAULT 0,
	damage_dealt  INTEGER NOT NULL DEFAULT 0,
	kills         INTEGER NOT NULL DEFAULT 0,
	headshots     INTEGER NOT NULL DEFAULT 0,
	PRIMARY KEY (match_id, map_number, account_id, weapon),
	FOREIGN KEY (match_id, map_number) REFERENCES match_maps(match_id, map_number) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS gather_weapon_stats_account ON gather_weapon_stats(account_id);
CREATE INDEX IF NOT EXISTS gather_weapon_stats_weapon ON gather_weapon_stats(weapon);

-- Heatmap points for each gather map: where each player's kills, deaths, captures, flag
-- grabs and flag returns happened. Written with the map and shown on the gather page.
CREATE TABLE IF NOT EXISTS match_map_events (
	match_id   INTEGER NOT NULL,
	map_number INTEGER NOT NULL,
	account_id INTEGER NOT NULL REFERENCES accounts(id),
	kind       TEXT NOT NULL CHECK (kind IN ('kill', 'death', 'capture', 'grab', 'return')),
	x          REAL NOT NULL DEFAULT 0,
	y          REAL NOT NULL DEFAULT 0,
	FOREIGN KEY (match_id, map_number) REFERENCES match_maps(match_id, map_number) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS match_map_events_map ON match_map_events(match_id, map_number);

-- Deathmatch rounds: free-for-all matches played from the waiting room before a gather
-- starts. The server writes one row when the round ends; reason says why it ended. Every
-- deathmatch_stats row belongs to one round and is removed with it.
CREATE TABLE IF NOT EXISTS deathmatch_rounds (
	id               INTEGER PRIMARY KEY AUTOINCREMENT,
	map_name         TEXT NOT NULL,
	started_at       INTEGER NOT NULL,
	ended_at         INTEGER NOT NULL,
	duration_seconds INTEGER NOT NULL DEFAULT 0,
	reason           TEXT NOT NULL DEFAULT 'time' CHECK (reason IN ('time', 'gather', 'server'))
);

CREATE INDEX IF NOT EXISTS deathmatch_rounds_ended ON deathmatch_rounds(ended_at DESC);

-- One row per player per deathmatch round. account_id links to the platform account;
-- username is the name as it was during the round.
CREATE TABLE IF NOT EXISTS deathmatch_stats (
	round_id      INTEGER NOT NULL REFERENCES deathmatch_rounds(id) ON DELETE CASCADE,
	account_id    INTEGER NOT NULL REFERENCES accounts(id),
	username      TEXT NOT NULL,
	kills         INTEGER NOT NULL DEFAULT 0,
	deaths        INTEGER NOT NULL DEFAULT 0,
	won           INTEGER NOT NULL DEFAULT 0,
	damage_dealt  INTEGER NOT NULL DEFAULT 0,
	damage_taken  INTEGER NOT NULL DEFAULT 0,
	headshots     INTEGER NOT NULL DEFAULT 0,
	shots_fired   INTEGER NOT NULL DEFAULT 0,
	shots_hit     INTEGER NOT NULL DEFAULT 0,
	PRIMARY KEY (round_id, account_id)
);

CREATE INDEX IF NOT EXISTS deathmatch_stats_account ON deathmatch_stats(account_id);

-- Per-weapon stats for each player and deathmatch round.
CREATE TABLE IF NOT EXISTS deathmatch_weapon_stats (
	round_id      INTEGER NOT NULL REFERENCES deathmatch_rounds(id) ON DELETE CASCADE,
	account_id    INTEGER NOT NULL REFERENCES accounts(id),
	weapon        TEXT NOT NULL,
	shots_fired   INTEGER NOT NULL DEFAULT 0,
	shots_hit     INTEGER NOT NULL DEFAULT 0,
	damage_dealt  INTEGER NOT NULL DEFAULT 0,
	kills         INTEGER NOT NULL DEFAULT 0,
	headshots     INTEGER NOT NULL DEFAULT 0,
	PRIMARY KEY (round_id, account_id, weapon)
);

CREATE INDEX IF NOT EXISTS deathmatch_weapon_stats_account ON deathmatch_weapon_stats(account_id);
CREATE INDEX IF NOT EXISTS deathmatch_weapon_stats_weapon ON deathmatch_weapon_stats(weapon);

-- Separate TrueSkill rating for the waiting-room deathmatch (free-for-all). The
-- displayed MMR is derived from mu exactly like gather MMR; rounds and wins are derived
-- from deathmatch_stats.
CREATE TABLE IF NOT EXISTS deathmatch_ratings (
	account_id INTEGER PRIMARY KEY REFERENCES accounts(id) ON DELETE CASCADE,
	mmr        INTEGER NOT NULL DEFAULT 1000,
	mu         REAL NOT NULL DEFAULT 25.0,
	sigma      REAL NOT NULL DEFAULT 8.333333333333334,
	updated_at INTEGER NOT NULL DEFAULT 0
);

CREATE INDEX IF NOT EXISTS deathmatch_ratings_mmr ON deathmatch_ratings(mmr DESC);

-- Honour votes cast at the end of a completed gather. Each voter can pick one player to
-- honour and one to dishonour; the primary key allows at most one vote of each kind per
-- voter per gather. A player's honour score is the honours they received minus the
-- dishonours they received.
CREATE TABLE IF NOT EXISTS gather_honours (
	match_id          INTEGER NOT NULL REFERENCES matches(id) ON DELETE CASCADE,
	voter_account_id  INTEGER NOT NULL REFERENCES accounts(id),
	target_account_id INTEGER NOT NULL REFERENCES accounts(id),
	kind              TEXT NOT NULL CHECK (kind IN ('honour', 'dishonour')),
	created_at        INTEGER NOT NULL,
	PRIMARY KEY (match_id, voter_account_id, kind)
);

CREATE INDEX IF NOT EXISTS gather_honours_target ON gather_honours(target_account_id, kind);

-- The editable part of a player's public profile. A missing row means all defaults:
-- no faction, empty gender and hobbies, never updated.
CREATE TABLE IF NOT EXISTS account_profiles (
	account_id INTEGER PRIMARY KEY REFERENCES accounts(id) ON DELETE CASCADE,
	faction    TEXT NOT NULL DEFAULT '' CHECK (faction IN ('', 'communists', 'fascists')),
	gender     TEXT NOT NULL DEFAULT '',
	hobbies    TEXT NOT NULL DEFAULT '',
	privacy_level TEXT NOT NULL DEFAULT 'public' CHECK (privacy_level IN ('public', 'friends', 'private')),
	updated_at INTEGER NOT NULL DEFAULT 0
);

-- One uploaded avatar per account. mime is the content type detected from the bytes, not
-- what the client claimed; the platform serves the data from /avatars/{username}.
CREATE TABLE IF NOT EXISTS account_avatars (
	account_id INTEGER PRIMARY KEY REFERENCES accounts(id) ON DELETE CASCADE,
	mime       TEXT NOT NULL,
	data       BLOB NOT NULL,
	updated_at INTEGER NOT NULL
);

-- One clan per owner. Names and tags are unique case-insensitively, and the faction is the
-- owner's faction when the clan is created; every member must share it.
CREATE TABLE IF NOT EXISTS clans (
	id               INTEGER PRIMARY KEY AUTOINCREMENT,
	name             TEXT NOT NULL COLLATE NOCASE UNIQUE,
	tag              TEXT NOT NULL COLLATE NOCASE UNIQUE,
	owner_account_id INTEGER NOT NULL REFERENCES accounts(id),
	faction          TEXT NOT NULL DEFAULT '' CHECK (faction IN ('', 'communists', 'fascists')),
	created_at       INTEGER NOT NULL
);

-- clan_members.account_id is UNIQUE, so one account can be in at most one clan.
CREATE TABLE IF NOT EXISTS clan_members (
	clan_id    INTEGER NOT NULL REFERENCES clans(id) ON DELETE CASCADE,
	account_id INTEGER NOT NULL UNIQUE REFERENCES accounts(id) ON DELETE CASCADE,
	role       TEXT NOT NULL DEFAULT 'member' CHECK (role IN ('owner', 'member')),
	joined_at  INTEGER NOT NULL,
	PRIMARY KEY (clan_id, account_id)
);

CREATE INDEX IF NOT EXISTS clan_members_clan ON clan_members(clan_id);

-- Friendships are stored both ways: one row per direction. Removing a friend deletes both
-- rows; accepting a friend request inserts both with the same created_at.
CREATE TABLE IF NOT EXISTS friends (
	account_id        INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
	friend_account_id INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
	created_at        INTEGER NOT NULL,
	PRIMARY KEY (account_id, friend_account_id),
	CHECK (account_id != friend_account_id)
);

-- Pending friend requests. Accepting one creates both friends rows and removes it.
CREATE TABLE IF NOT EXISTS friend_requests (
	from_account_id INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
	to_account_id   INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
	created_at      INTEGER NOT NULL,
	PRIMARY KEY (from_account_id, to_account_id),
	CHECK (from_account_id != to_account_id)
);

CREATE INDEX IF NOT EXISTS friend_requests_to ON friend_requests(to_account_id);

-- Unified social chat: one row per faction, clan or direct message. The platform writes
-- these through /api/social/chat; the gather server polls this table directly and
-- delivers new rows (id > its cursor) to online players, so the columns are a contract.
-- faction is set only for channel 'faction'; clan_id only for 'clan'; target_account_id
-- only for 'dm'. Text is trimmed, single-line and at most 200 code points.
CREATE TABLE IF NOT EXISTS social_messages (
	id                INTEGER PRIMARY KEY AUTOINCREMENT,
	channel           TEXT NOT NULL CHECK (channel IN ('faction', 'clan', 'dm')),
	faction           TEXT NOT NULL DEFAULT '' CHECK (faction IN ('', 'communists', 'fascists')),
	clan_id           INTEGER REFERENCES clans(id) ON DELETE CASCADE,
	sender_account_id INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
	target_account_id INTEGER REFERENCES accounts(id) ON DELETE CASCADE,
	text              TEXT NOT NULL,
	created_at        INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS social_messages_faction ON social_messages(faction, id);
CREATE INDEX IF NOT EXISTS social_messages_clan ON social_messages(clan_id, id);
CREATE INDEX IF NOT EXISTS social_messages_target ON social_messages(target_account_id, id);
CREATE INDEX IF NOT EXISTS social_messages_sender ON social_messages(sender_account_id, id);

-- Super Soldat Mates (SSM) ratings and career stats: one row per account that has
-- played, with its own free-for-all TrueSkill rating separate from gather and deathmatch
-- MMR. games/wins/losses count matches, and kills/deaths/damage/shots are summed over
-- matches. The gather server upserts these rows at the end of each completed SSM match.
CREATE TABLE IF NOT EXISTS ssm_ratings (
	account_id     INTEGER PRIMARY KEY REFERENCES accounts(id) ON DELETE CASCADE,
	mmr            INTEGER NOT NULL DEFAULT 1000,
	mu             REAL NOT NULL DEFAULT 25.0,
	sigma          REAL NOT NULL DEFAULT 8.333333333333334,
	games          INTEGER NOT NULL DEFAULT 0,
	wins           INTEGER NOT NULL DEFAULT 0,
	losses         INTEGER NOT NULL DEFAULT 0,
	kills          INTEGER NOT NULL DEFAULT 0,
	deaths         INTEGER NOT NULL DEFAULT 0,
	damage_dealt   INTEGER NOT NULL DEFAULT 0,
	damage_taken   INTEGER NOT NULL DEFAULT 0,
	headshots      INTEGER NOT NULL DEFAULT 0,
	shots_fired    INTEGER NOT NULL DEFAULT 0,
	shots_hit      INTEGER NOT NULL DEFAULT 0,
	updated_at     INTEGER NOT NULL DEFAULT 0
);

-- Legacy 1v1 SSM match history: retained for existing databases, no longer written.
-- The free-for-all rating and career totals live in ssm_ratings above.
CREATE TABLE IF NOT EXISTS ssm_matches (
	id                INTEGER PRIMARY KEY AUTOINCREMENT,
	winner_account_id INTEGER NOT NULL REFERENCES accounts(id),
	loser_account_id  INTEGER NOT NULL REFERENCES accounts(id),
	winner_fighter    TEXT NOT NULL,
	loser_fighter     TEXT NOT NULL,
	winner_mmr_before INTEGER NOT NULL,
	winner_mmr_after  INTEGER NOT NULL,
	loser_mmr_before  INTEGER NOT NULL,
	loser_mmr_after   INTEGER NOT NULL,
	winner_rounds     INTEGER NOT NULL DEFAULT 0,
	loser_rounds      INTEGER NOT NULL DEFAULT 0,
	ended_at          INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS ssm_matches_ended ON ssm_matches(ended_at DESC);
CREATE INDEX IF NOT EXISTS ssm_matches_winner ON ssm_matches(winner_account_id, id);
CREATE INDEX IF NOT EXISTS ssm_matches_loser ON ssm_matches(loser_account_id, id);
CREATE INDEX IF NOT EXISTS ssm_ratings_mmr ON ssm_ratings(mmr DESC, wins DESC);

-- Public-lobby handoff. The public server keeps the queue and deathmatch; a free
-- gather match server advertises itself in gather_workers. When six players are queued
-- the lobby reserves a worker in gather_assignments and writes the six accounts in
-- roster order (Alpha's three first), with captain_mask's bits for the two captains.
-- Workers claim their offered assignment and start the gather when all six connect.
CREATE TABLE IF NOT EXISTS gather_workers (
	address        TEXT PRIMARY KEY,
	state          TEXT NOT NULL DEFAULT 'idle' CHECK (state IN ('idle', 'reserved', 'playing')),
	assignment_id  INTEGER NOT NULL DEFAULT 0,
	last_seen_at   INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS gather_assignments (
	id             INTEGER PRIMARY KEY AUTOINCREMENT,
	worker_address TEXT NOT NULL,
	state          TEXT NOT NULL DEFAULT 'offered' CHECK (state IN ('offered', 'claimed', 'active', 'done', 'cancelled', 'expired')),
	created_at     INTEGER NOT NULL,
	expires_at     INTEGER NOT NULL,
	account0       INTEGER NOT NULL,
	account1       INTEGER NOT NULL,
	account2       INTEGER NOT NULL,
	account3       INTEGER NOT NULL,
	account4       INTEGER NOT NULL,
	account5       INTEGER NOT NULL,
	captain_mask   INTEGER NOT NULL DEFAULT 0
);

CREATE INDEX IF NOT EXISTS gather_assignments_worker ON gather_assignments(worker_address, state, id);
CREATE INDEX IF NOT EXISTS gather_assignments_expiry ON gather_assignments(state, expires_at);

-- Community clips: short in-game recordings uploaded from the client, with an optional
-- match voice track. week is the ISO week of created_at (UTC, Monday start) and decides
-- the clip of the week; demo and voice are the raw file bytes (the demo is the .srdm
-- file, voice is a PCM WAV). source is the original uploaded MJPEG AVI and game_audio
-- the uploaded game-sounds WAV, kept so the game client can replay the clip in a window;
-- video is the transcoded MP4 the website plays. Clips are removed automatically after
-- 3 distinct reports.
CREATE TABLE IF NOT EXISTS clips (
	id               INTEGER PRIMARY KEY AUTOINCREMENT,
	account_id       INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
	username         TEXT NOT NULL,
	title            TEXT NOT NULL,
	map_name         TEXT NOT NULL DEFAULT '',
	duration_seconds INTEGER NOT NULL DEFAULT 0,
	demo             BLOB NOT NULL,
	voice            BLOB,
	video            BLOB,
	source           BLOB,
	game_audio       BLOB,
	created_at       INTEGER NOT NULL,
	week             TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS clips_created ON clips(created_at DESC);
CREATE INDEX IF NOT EXISTS clips_account ON clips(account_id);

-- One row per report. reporter is an opaque key set by the platform ("account:<id>" for a
-- signed-in reporter, "ip:<address>" for a guest); it is never shown to other players. The
-- primary key keeps a reporter to one report per clip, and rows go with their clip.
CREATE TABLE IF NOT EXISTS clip_reports (
	clip_id    INTEGER NOT NULL REFERENCES clips(id) ON DELETE CASCADE,
	reporter   TEXT NOT NULL,
	created_at INTEGER NOT NULL,
	PRIMARY KEY (clip_id, reporter)
);

-- Community-written news. The eight official news items stay in the platform's code; rows
-- here are written by registered players (account_id) and shown first, newest first, on
-- /news and in the game client's News tab. Text is plain text; paragraphs are separated
-- by a blank line.
CREATE TABLE IF NOT EXISTS news (
	id         INTEGER PRIMARY KEY AUTOINCREMENT,
	account_id INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
	author     TEXT NOT NULL,
	tag        TEXT NOT NULL DEFAULT 'Community',
	title      TEXT NOT NULL,
	body       TEXT NOT NULL,
	created_at INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS news_created ON news(created_at DESC, id DESC);
CREATE INDEX IF NOT EXISTS news_account ON news(account_id);

-- Run and Rope Run: official route revisions, every finished run for audit, and each
-- account's best time on each active route. One active revision exists per mode and map.
-- Points are derived from the top three of each active map: 1st 3, 2nd 2, 3rd 1.
CREATE TABLE IF NOT EXISTS run_routes (
	mode          TEXT NOT NULL CHECK (mode IN ('run', 'rope')),
	map_name      TEXT NOT NULL,
	revision      INTEGER NOT NULL,
	active        INTEGER NOT NULL DEFAULT 1,
	registered_at INTEGER NOT NULL DEFAULT 0,
	PRIMARY KEY (mode, map_name, revision)
);

CREATE UNIQUE INDEX IF NOT EXISTS run_routes_one_active ON run_routes(mode, map_name) WHERE active = 1;

CREATE TABLE IF NOT EXISTS run_runs (
	id          INTEGER PRIMARY KEY AUTOINCREMENT,
	mode        TEXT NOT NULL CHECK (mode IN ('run', 'rope')),
	map_name    TEXT NOT NULL,
	revision    INTEGER NOT NULL,
	account_id  INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
	username    TEXT NOT NULL,
	ticks       INTEGER NOT NULL,
	achieved_at INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS run_runs_account ON run_runs(account_id, achieved_at DESC);
CREATE INDEX IF NOT EXISTS run_runs_map ON run_runs(mode, map_name, achieved_at DESC);

CREATE TABLE IF NOT EXISTS run_bests (
	mode        TEXT NOT NULL CHECK (mode IN ('run', 'rope')),
	map_name    TEXT NOT NULL,
	revision    INTEGER NOT NULL,
	account_id  INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
	ticks       INTEGER NOT NULL,
	achieved_at INTEGER NOT NULL,
	PRIMARY KEY (mode, map_name, revision, account_id)
);

CREATE INDEX IF NOT EXISTS run_bests_rank ON run_bests(mode, map_name, revision, ticks, achieved_at);
