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
	if !gdb_exec(conn, GATHER_SCHEMA) {
		log.errorf("gather database %s: the schema couldn't be made", path)
		sqlite3_close_v2(conn)
		return
	}
	db = {conn = conn, path = strings.clone(path)}
	ok = true
	return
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
		SELECT a.id, a.username, a.mmr, COALESCE(c.tag, '')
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
		id       = gdb_col_i64(stmt, 0),
		username = gdb_col_text(stmt, 1),
		mmr      = i32(gdb_col_i64(stmt, 2)),
		clan_tag = gdb_col_text(stmt, 3),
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
