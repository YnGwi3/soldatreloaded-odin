package server

import "core:c"
import "core:crypto/sha2"
import "core:log"
import "core:strings"
import "core:time"

// The gather's direct SQLite access. The platform owns accounts, sessions and the
// statement bodies (platform/internal/store/schema.sql); the server verifies a session
// token, reads the six players' MMR, and writes each match, map and player stat.
//
// One connection, used only from the server's loop, so no locking of our own is needed.
// SQLite's WAL mode lets the website read and write the same file meanwhile.

Gather_DB :: struct {
	conn: ^Sqlite,
	path: string,
}

Gather_Account :: struct {
	id:       i64,
	username: string,
	clan_tag: string, // the account's clan tag, or "" when not in a clan
	mmr:      i32,
	mmr_mu:    f64,
	mmr_sigma: f64,
	banned_at: i64,
	ban_reason: string,
}

gather_db_open :: proc(path: string) -> (db: Gather_DB, ok: bool) {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	conn: ^Sqlite
	if sqlite3_open_v2(cpath, &conn, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) != SQLITE_OK {
		log.errorf("gather database %s can't be opened: %s", path, sqlite3_errmsg(conn) if conn != nil else "no memory")
		sqlite3_close_v2(conn)
		return
	}
	sqlite3_busy_timeout(conn, 5000)
	if !gdb_exec(conn, "PRAGMA journal_mode = WAL; PRAGMA foreign_keys = ON;") {
		sqlite3_close_v2(conn)
		return
	}
	if !gather_db_migrate_legacy_tables(conn) {
		log.errorf("gather database %s: the old SSM tables couldn't be renamed", path)
		sqlite3_close_v2(conn)
		return
	}
	if !gdb_exec(conn, GATHER_SCHEMA) {
		log.errorf("gather database %s: the schema couldn't be made", path)
		sqlite3_close_v2(conn)
		return
	}
	if !gather_db_migrate_schema(conn) {
		log.errorf("gather database %s: the new columns couldn't be made", path)
		sqlite3_close_v2(conn)
		return
	}
	if !gather_db_backfill_deathmatch_ratings(conn) {
		log.errorf("gather database %s: the deathmatch ratings couldn't be seeded", path)
		sqlite3_close_v2(conn)
		return
	}
	db = {conn = conn, path = strings.clone(path)}
	ok = true
	return
}

@(private = "file")
gather_db_table_exists :: proc(conn: ^Sqlite, name: string) -> (exists: bool, ok: bool) {
	stmt, prepared := gdb_prepare(conn, `SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?`)
	if !prepared || stmt == nil do return false, false
	defer gdb_finalize(stmt)
	if !gdb_bind_text(stmt, 1, name) do return false, false
	row, step_ok := gdb_step(stmt)
	if !step_ok do return false, false
	if !row do return false, true
	return gdb_col_i64(stmt, 0) > 0, true
}

// Existing databases created with the old Super Soldat Mates table names are moved onto
// the current ssm_* tables before GATHER_SCHEMA runs.
@(private = "file")
gather_db_migrate_legacy_tables :: proc(conn: ^Sqlite) -> bool {
	pairs := [2][2]string{
		{"ssf3_ratings", "ssm_ratings"},
		{"ssf3_matches", "ssm_matches"},
	}
	for pair in pairs {
		old_name, new_name := pair[0], pair[1]
		old_exists, old_ok := gather_db_table_exists(conn, old_name)
		if !old_ok do return false
		if !old_exists do continue
		new_exists, new_ok := gather_db_table_exists(conn, new_name)
		if !new_ok do return false
		if new_exists {
			if !gdb_exec(conn, strings.concatenate({"DROP TABLE ", old_name, ";"}, context.temp_allocator)) do return false
			continue
		}
		if !gdb_exec(conn, strings.concatenate({"ALTER TABLE ", old_name, " RENAME TO ", new_name, ";"}, context.temp_allocator)) do return false
	}
	indexes := [4]string{"ssf3_matches_ended", "ssf3_matches_winner", "ssf3_matches_loser", "ssf3_ratings_mmr"}
	for index in indexes {
		if !gdb_exec(conn, strings.concatenate({"DROP INDEX IF EXISTS ", index, ";"}, context.temp_allocator)) do return false
	}
	return true
}

// Existing databases were created before TrueSkill. Add the two rating columns and
// preserve each account's displayed MMR by deriving its initial mean. Fresh databases
// already have both columns from GATHER_SCHEMA, so this is a no-op there.
@(private = "file")
gather_db_table_has_column :: proc(conn: ^Sqlite, pragma, column: string) -> bool {
	stmt, prepared := gdb_prepare(conn, pragma)
	if !prepared || stmt == nil do return false
	defer gdb_finalize(stmt)
	for {
		row, ok := gdb_step(stmt)
		if !ok || !row do break
		if gdb_col_text(stmt, 1) == column do return true
	}
	return false
}

@(private = "file")
gather_db_migrate_schema :: proc(conn: ^Sqlite) -> bool {
	added_mu := false
	if !gather_db_table_has_column(conn, "PRAGMA table_info(accounts)", "mmr_mu") {
		if !gdb_exec(conn, "ALTER TABLE accounts ADD COLUMN mmr_mu REAL NOT NULL DEFAULT 25.0;") do return false
		added_mu = true
	}
	if !gather_db_table_has_column(conn, "PRAGMA table_info(accounts)", "mmr_sigma") {
		if !gdb_exec(conn, "ALTER TABLE accounts ADD COLUMN mmr_sigma REAL NOT NULL DEFAULT 8.333333333333334;") do return false
	}
	if !gather_db_table_has_column(conn, "PRAGMA table_info(accounts)", "banned_at") {
		if !gdb_exec(conn, "ALTER TABLE accounts ADD COLUMN banned_at INTEGER NOT NULL DEFAULT 0;") do return false
	}
	if !gather_db_table_has_column(conn, "PRAGMA table_info(accounts)", "ban_reason") {
		if !gdb_exec(conn, "ALTER TABLE accounts ADD COLUMN ban_reason TEXT NOT NULL DEFAULT '';") do return false
	}
	if !gather_db_table_has_column(conn, "PRAGMA table_info(player_map_stats)", "assists") {
		if !gdb_exec(conn, "ALTER TABLE player_map_stats ADD COLUMN assists INTEGER NOT NULL DEFAULT 0;") do return false
	}
	if !gather_db_table_has_column(conn, "PRAGMA table_info(deathmatch_stats)", "won") {
		if !gdb_exec(conn, "ALTER TABLE deathmatch_stats ADD COLUMN won INTEGER NOT NULL DEFAULT 0;") do return false
		if !gdb_exec(conn, "UPDATE deathmatch_stats SET won = 1 WHERE kills > 0 AND kills = (SELECT MAX(other.kills) FROM deathmatch_stats other WHERE other.round_id = deathmatch_stats.round_id);") do return false
	}
	scoring_columns := [?]string{
		"clean_caps INTEGER NOT NULL DEFAULT 0",
		"flag_carry_seconds INTEGER NOT NULL DEFAULT 0",
		"carrier_kills INTEGER NOT NULL DEFAULT 0",
		"covering_kills INTEGER NOT NULL DEFAULT 0",
		"return_value REAL NOT NULL DEFAULT 0",
	}
	for col in scoring_columns {
		name := col[:strings.index_byte(col, ' ')]
		if gather_db_table_has_column(conn, "PRAGMA table_info(player_map_stats)", name) do continue
		if !gdb_exec(conn, strings.concatenate({"ALTER TABLE player_map_stats ADD COLUMN ", col, ";"}, context.temp_allocator)) do return false
	}
	if added_mu {
		if !gdb_exec(conn, "UPDATE accounts SET mmr_mu = 25.0 + (mmr - 1000) / 8.0;") do return false
	}
	ssm_columns := [?]string{
		"mu REAL NOT NULL DEFAULT 25.0",
		"sigma REAL NOT NULL DEFAULT 8.333333333333334",
		"kills INTEGER NOT NULL DEFAULT 0",
		"deaths INTEGER NOT NULL DEFAULT 0",
		"damage_dealt INTEGER NOT NULL DEFAULT 0",
		"damage_taken INTEGER NOT NULL DEFAULT 0",
		"headshots INTEGER NOT NULL DEFAULT 0",
		"shots_fired INTEGER NOT NULL DEFAULT 0",
		"shots_hit INTEGER NOT NULL DEFAULT 0",
	}
	added_ssm_mu := false
	for col in ssm_columns {
		name := col[:strings.index_byte(col, ' ')]
		if gather_db_table_has_column(conn, "PRAGMA table_info(ssm_ratings)", name) do continue
		if !gdb_exec(conn, strings.concatenate({"ALTER TABLE ssm_ratings ADD COLUMN ", col, ";"}, context.temp_allocator)) do return false
		if name == "mu" do added_ssm_mu = true
	}
	if added_ssm_mu {
		if !gdb_exec(conn, "UPDATE ssm_ratings SET mu = 25.0 + (mmr - 1000) / 8.0;") do return false
	}
	if !gather_db_table_has_column(conn, "PRAGMA table_info(clips)", "video") {
		if !gdb_exec(conn, "ALTER TABLE clips ADD COLUMN video BLOB;") do return false
	}
	if !gather_db_table_has_column(conn, "PRAGMA table_info(clips)", "source") {
		if !gdb_exec(conn, "ALTER TABLE clips ADD COLUMN source BLOB;") do return false
	}
	if !gather_db_table_has_column(conn, "PRAGMA table_info(clips)", "game_audio") {
		if !gdb_exec(conn, "ALTER TABLE clips ADD COLUMN game_audio BLOB;") do return false
	}
	return true
}

@(private = "file")
gather_db_save_deathmatch_rating :: proc(conn: ^Sqlite, account_id: i64, rating: TrueSkill_Rating, now: i64) -> bool {
	stmt, prepared := gdb_prepare(conn, `
		INSERT INTO deathmatch_ratings (account_id, mmr, mu, sigma, updated_at)
		VALUES (?, ?, ?, ?, ?)
		ON CONFLICT(account_id) DO UPDATE SET
			mmr = excluded.mmr, mu = excluded.mu, sigma = excluded.sigma, updated_at = excluded.updated_at`)
	if !prepared || stmt == nil do return false
	defer gdb_finalize(stmt)
	good := gdb_bind_i64(stmt, 1, account_id) &&
		gdb_bind_i64(stmt, 2, i64(trueskill_mmr(rating.mu))) &&
		gdb_bind_f64(stmt, 3, rating.mu) &&
		gdb_bind_f64(stmt, 4, rating.sigma) &&
		gdb_bind_i64(stmt, 5, now)
	if good do _, good = gdb_step(stmt)
	return good
}

// Read the stored rating of one participant, or the defaults for a new one; does not
// write a default row unless the round is actually rated.
@(private = "file")
gather_db_deathmatch_rating :: proc(conn: ^Sqlite, account_id: i64) -> (rating: TrueSkill_Rating, ok: bool) {
	rating = {TRUESKILL_MU, TRUESKILL_SIGMA}
	stmt, prepared := gdb_prepare(conn, `SELECT mu, sigma FROM deathmatch_ratings WHERE account_id = ?`)
	if !prepared || stmt == nil do return {}, false
	defer gdb_finalize(stmt)
	if !gdb_bind_i64(stmt, 1, account_id) do return {}, false
	row, step_ok := gdb_step(stmt)
	if !step_ok do return {}, false
	if row {
		rating.mu = gdb_col_f64(stmt, 0)
		rating.sigma = gdb_col_f64(stmt, 1)
	}
	return rating, true
}

// Update the separate deathmatch TrueSkill ratings of one saved round. The caller owns
// the transaction. A round with no kill has no winner, so it is not rated.
gather_db_update_deathmatch_ratings :: proc(
	conn: ^Sqlite,
	accounts: []i64,
	kills: []i64,
	now: i64,
) -> bool {
	if len(accounts) != len(kills) || len(accounts) > MAX_PLAYERS do return false
	max_kills: i64
	for k in kills do if k > max_kills do max_kills = k
	if max_kills <= 0 do return true
	ratings: [MAX_PLAYERS]TrueSkill_Rating
	for account_id, i in accounts {
		rating, ok := gather_db_deathmatch_rating(conn, account_id)
		if !ok do return false
		ratings[i] = rating
	}
	if !trueskill_ffa_update(ratings[:len(accounts)], kills) do return false
	for account_id, i in accounts {
		if !gather_db_save_deathmatch_rating(conn, account_id, ratings[i], now) do return false
	}
	return true
}

// Existing databases predate the separate deathmatch rating. Replay their saved rounds
// once, in time order, so the first deathmatch ladder already reflects old wins and
// losses. New databases have no rounds and nothing to replay.
@(private = "file")
gather_db_backfill_deathmatch_ratings :: proc(conn: ^Sqlite) -> bool {
	{
		stmt, prepared := gdb_prepare(conn, `SELECT COUNT(*) FROM deathmatch_ratings`)
		if !prepared || stmt == nil do return false
		defer gdb_finalize(stmt)
		row, ok := gdb_step(stmt)
		if !ok || !row || gdb_col_i64(stmt, 0) > 0 do return ok && row
	}
	{
		stmt, prepared := gdb_prepare(conn, `SELECT COUNT(*) FROM deathmatch_stats`)
		if !prepared || stmt == nil do return false
		defer gdb_finalize(stmt)
		row, ok := gdb_step(stmt)
		if !ok || !row do return false
		if gdb_col_i64(stmt, 0) == 0 do return true
	}
	if !gdb_exec(conn, "BEGIN IMMEDIATE;") do return false
	ok := true
	stmt, prepared := gdb_prepare(conn, `SELECT id, ended_at FROM deathmatch_rounds ORDER BY ended_at, id`)
	if !prepared || stmt == nil {
		ok = false
	} else {
		for {
			row, step_ok := gdb_step(stmt)
			if !step_ok || !row do break
			round_id := gdb_col_i64(stmt, 0)
			ended_at := gdb_col_i64(stmt, 1)
			participants: [MAX_PLAYERS]i64
			kills: [MAX_PLAYERS]i64
			count := 0
			pstmt, pprepared := gdb_prepare(conn, `
				SELECT account_id, kills FROM deathmatch_stats WHERE round_id = ? ORDER BY account_id`)
			if !pprepared || pstmt == nil {
				ok = false
				break
			}
			if !gdb_bind_i64(pstmt, 1, round_id) {
				ok = false
				gdb_finalize(pstmt)
				break
			}
			for {
				prow, pok := gdb_step(pstmt)
				if !pok || !prow do break
				if count >= MAX_PLAYERS {
					ok = false
					break
				}
				participants[count] = gdb_col_i64(pstmt, 0)
				kills[count] = gdb_col_i64(pstmt, 1)
				count += 1
			}
			gdb_finalize(pstmt)
			if !ok do break
			if !gather_db_update_deathmatch_ratings(conn, participants[:count], kills[:count], ended_at) {
				ok = false
				break
			}
		}
		gdb_finalize(stmt)
	}
	if ok {
		ok = gdb_exec(conn, "COMMIT;")
	} else {
		gdb_exec(conn, "ROLLBACK;")
	}
	return ok
}

gather_db_close :: proc(db: ^Gather_DB) {
	if db.conn != nil do sqlite3_close_v2(db.conn)
	delete(db.path)
	db^ = {}
}

// Every statement in sql, no parameters. True if all ran.
gdb_exec :: proc(conn: ^Sqlite, sql: string) -> bool {
	at := raw_data(sql)
	left := len(sql)
	for left > 0 {
		stmt: ^Sqlite_Stmt
		tail: [^]u8
		if sqlite3_prepare_v2(conn, at, c.int(left), &stmt, &tail) != SQLITE_OK {
			log.errorf("gather db: %s", sqlite3_errmsg(conn))
			return false
		}
		left -= int(uintptr(tail) - uintptr(at))
		at = tail
		if stmt == nil do continue
		rc := sqlite3_step(stmt)
		sqlite3_finalize(stmt)
		if rc != SQLITE_DONE && rc != SQLITE_ROW {
			log.errorf("gather db: %s", sqlite3_errmsg(conn))
			return false
		}
	}
	return true
}

gdb_prepare :: proc(conn: ^Sqlite, sql: string) -> (stmt: ^Sqlite_Stmt, ok: bool) {
	text := strings.clone_to_cstring(sql, context.temp_allocator)
	if sqlite3_prepare_v2(conn, ([^]u8)(text), c.int(len(sql)), &stmt, nil) != SQLITE_OK {
		log.errorf("gather db: %s", sqlite3_errmsg(conn))
		return
	}
	return stmt, true
}

gdb_finalize :: proc(stmt: ^Sqlite_Stmt) {
	if stmt != nil do sqlite3_finalize(stmt)
}

gdb_step :: proc(stmt: ^Sqlite_Stmt) -> (row: bool, ok: bool) {
	switch sqlite3_step(stmt) {
	case SQLITE_ROW: return true, true
	case SQLITE_DONE: return false, true
	}
	return false, false
}

gdb_bind_i64 :: proc(stmt: ^Sqlite_Stmt, index: c.int, value: i64) -> bool {
	return sqlite3_bind_int64(stmt, index, value) == SQLITE_OK
}

gdb_bind_f64 :: proc(stmt: ^Sqlite_Stmt, index: c.int, value: f64) -> bool {
	return sqlite3_bind_double(stmt, index, value) == SQLITE_OK
}

gdb_bind_text :: proc(stmt: ^Sqlite_Stmt, index: c.int, value: string) -> bool {
	text := strings.clone_to_cstring(value, context.temp_allocator)
	return sqlite3_bind_text(stmt, index, ([^]u8)(text), c.int(len(value)), SQLITE_TRANSIENT) == SQLITE_OK
}

gdb_bind_blob :: proc(stmt: ^Sqlite_Stmt, index: c.int, value: []u8) -> bool {
	if len(value) == 0 do return sqlite3_bind_null(stmt, index) == SQLITE_OK
	return sqlite3_bind_blob(stmt, index, rawptr(raw_data(value)), c.int(len(value)), SQLITE_TRANSIENT) == SQLITE_OK
}

gdb_bind_null :: proc(stmt: ^Sqlite_Stmt, index: c.int) -> bool {
	return sqlite3_bind_null(stmt, index) == SQLITE_OK
}

gdb_col_i64 :: proc(stmt: ^Sqlite_Stmt, column: c.int) -> i64 {
	return sqlite3_column_int64(stmt, column)
}

gdb_col_f64 :: proc(stmt: ^Sqlite_Stmt, column: c.int) -> f64 {
	return sqlite3_column_double(stmt, column)
}

gdb_col_text :: proc(stmt: ^Sqlite_Stmt, column: c.int) -> string {
	text := sqlite3_column_text(stmt, column)
	n := sqlite3_column_bytes(stmt, column)
	if text == nil || n <= 0 do return ""
	return strings.clone(string(text[:n]), context.temp_allocator)
}

gdb_last_id :: proc(conn: ^Sqlite) -> i64 {
	return sqlite3_last_insert_rowid(conn)
}

// gather_db_authenticate checks a platform session token (the SHA-256 of the raw token
// is what sessions.data holds) and returns the account it belongs to. An expired or
// unknown token is simply no account.
gather_db_authenticate :: proc(db: ^Gather_DB, token: string) -> (account: Gather_Account, ok: bool) {
	if db.conn == nil || token == "" do return
	hash: [32]u8
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)token)
	sha2.final(&ctx, hash[:])
	stmt := gdb_prepare(db.conn, `
		SELECT a.id, a.username, a.mmr, a.mmr_mu, a.mmr_sigma, COALESCE(c.tag, ''), a.banned_at, a.ban_reason
		FROM sessions s
		JOIN accounts a ON a.id = s.account_id
		LEFT JOIN clan_members cm ON cm.account_id = a.id
		LEFT JOIN clans c ON c.id = cm.clan_id
		WHERE s.token_hash = ? AND s.expires_at > ?
		LIMIT 1`) or_return
	defer gdb_finalize(stmt)
	if !gdb_bind_blob(stmt, 1, hash[:]) || !gdb_bind_i64(stmt, 2, i64(time.to_unix_seconds(time.now()))) do return
	row, good := gdb_step(stmt)
	if !good || !row do return
	account = {
		id        = gdb_col_i64(stmt, 0),
		username  = gdb_col_text(stmt, 1),
		mmr       = i32(gdb_col_i64(stmt, 2)),
		mmr_mu    = gdb_col_f64(stmt, 3),
		mmr_sigma = gdb_col_f64(stmt, 4),
		clan_tag  = gdb_col_text(stmt, 5),
		banned_at = gdb_col_i64(stmt, 6),
		ban_reason = gdb_col_text(stmt, 7),
	}
	return account, true
}

// A gather server that died left its live match behind. Starting fresh marks those
// aborted so they never count toward profiles.
gather_db_abort_stale :: proc(db: ^Gather_DB) -> bool {
	stmt := gdb_prepare(db.conn, `UPDATE matches SET status = 'aborted', ended_at = ? WHERE status = 'live'`) or_return
	defer gdb_finalize(stmt)
	if !gdb_bind_i64(stmt, 1, i64(time.to_unix_seconds(time.now()))) do return false
	_, ok := gdb_step(stmt)
	return ok
}
