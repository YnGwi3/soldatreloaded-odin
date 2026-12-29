package server

import "core:log"
import "core:time"

import "../../core/game"
import res "../../core/resources"
import "../../core/utils"

// The run ranking's shared SQLite rows. The platform owns the statements and the site
// (platform/internal/store/schema.sql); the run server registers its official route
// revisions and writes every signed-in finish. A guest's run is played and shown, but
// has no account to belong to and is not saved.

// Registers the active revision of every run route in the server's map list. This
// is called after the shared database is open. False, with the reason logged, means the
// ranking tables couldn't be written; the server still runs, unranked.
run_rank_init :: proc(sv: ^Server) -> bool {
	if sv.gather.db.conn == nil || !game.mode_is_run(sv.settings.mode) do return true
	mode := game.run_route_mode_name(sv.settings.mode)
	now := i64(time.to_unix_seconds(time.now()))
	for map_name in sv.maps {
		route, ok := res.run_route_load(sv.options.data_dir, map_name, mode)
		if !ok do continue
		defer res.run_route_destroy(&route)
		if !run_db_register_route(sv, mode, map_name, route.revision, now) {
			log.errorf("run ranking: %s %s revision %d couldn't be registered", mode, map_name, route.revision)
			return false
		}
	}
	log.infof("run ranking: %s routes registered in %s", mode, sv.gather.db.path)
	return true
}

@(private = "file")
run_db_active_revision :: proc(conn: ^Sqlite, mode, map_name: string) -> (revision: i32, found, ok: bool) {
	stmt, prepared := gdb_prepare(conn, `
		SELECT revision FROM run_routes
		WHERE mode = ? AND map_name = ? AND active = 1
		LIMIT 1`)
	if !prepared || stmt == nil do return 0, false, false
	defer gdb_finalize(stmt)
	if !gdb_bind_text(stmt, 1, mode) || !gdb_bind_text(stmt, 2, map_name) do return 0, false, false
	row, step_ok := gdb_step(stmt)
	if !step_ok do return 0, false, false
	if !row do return 0, false, true
	return i32(gdb_col_i64(stmt, 0)), true, true
}

// Makes `revision` the active one only if it is newer than the board already in the
// database. An old server starting must never roll a newer route's board back. The
// check and the change share one immediate transaction, so two servers starting at once
// leave the higher revision active.
run_db_register_route :: proc(sv: ^Server, mode, map_name: string, revision: i32, now: i64) -> bool {
	conn := sv.gather.db.conn
	if !gdb_exec(conn, "BEGIN IMMEDIATE;") do return false
	committed := false
	defer if !committed do gdb_exec(conn, "ROLLBACK;")
	current, has_current, read_ok := run_db_active_revision(conn, mode, map_name)
	if !read_ok do return false
	if has_current && current >= revision {
		if !gdb_exec(conn, "COMMIT;") do return false
		committed = true
		return true
	}

	// Retire the old revision before activating this one: the partial unique index
	// allows one active row per mode and map.
	deactivate := gdb_prepare(conn, `
		UPDATE run_routes SET active = 0
		WHERE mode = ? AND map_name = ? AND active = 1`) or_return
	defer gdb_finalize(deactivate)
	if !gdb_bind_text(deactivate, 1, mode) || !gdb_bind_text(deactivate, 2, map_name) {
		return false
	}
	if _, ok := gdb_step(deactivate); !ok do return false

	insert := gdb_prepare(conn, `
		INSERT INTO run_routes(mode, map_name, revision, active, registered_at)
		VALUES (?, ?, ?, 1, ?)
		ON CONFLICT(mode, map_name, revision) DO UPDATE SET
			active = 1, registered_at = excluded.registered_at`) or_return
	defer gdb_finalize(insert)
	if !gdb_bind_text(insert, 1, mode) || !gdb_bind_text(insert, 2, map_name) ||
	   !gdb_bind_i64(insert, 3, i64(revision)) || !gdb_bind_i64(insert, 4, now) {
		return false
	}
	_, ok := gdb_step(insert)
	if !ok do return false
	if !gdb_exec(conn, "COMMIT;") do return false
	committed = true
	return true
}

// A signed-in runner's finish: every run is kept for audit, and the account's best is
// lowered only when this run is faster. The shared database is used by the server's
// loop only, so no locking of our own is needed.
run_record_finish :: proc(sv: ^Server, player: ^Player, finish: game.Run_Finish) {
	if sv.gather.db.conn == nil || !game.mode_is_run(sv.game.settings.mode) do return
	if player.account_id == 0 || !player.joined do return
	if !sv.game.run.has_route do return
	mode := game.run_route_mode_name(sv.game.settings.mode)
	map_name := utils.short_string_text(&sv.map_name)
	revision := sv.game.run.route.revision
	current, has_current, current_ok := run_db_active_revision(sv.gather.db.conn, mode, map_name)
	if !current_ok || !has_current || current != revision {
		log.warnf("run ranking: %s %s revision %d isn't active; the finish isn't ranked", mode, map_name, revision)
		return
	}
	now := i64(time.to_unix_seconds(time.now()))
	username := utils.short_string_text(&player.account_name)
	if username == "" do username = utils.short_string_text(&player.name)

	conn := sv.gather.db.conn
	history, history_ok := gdb_prepare(conn, `
		INSERT INTO run_runs(mode, map_name, revision, account_id, username, ticks, achieved_at)
		VALUES (?, ?, ?, ?, ?, ?, ?)`)
	if history_ok && history != nil {
		defer gdb_finalize(history)
		if gdb_bind_text(history, 1, mode) && gdb_bind_text(history, 2, map_name) &&
		   gdb_bind_i64(history, 3, i64(revision)) && gdb_bind_i64(history, 4, player.account_id) &&
		   gdb_bind_text(history, 5, username) && gdb_bind_i64(history, 6, i64(finish.ticks)) &&
		   gdb_bind_i64(history, 7, now) {
			if _, ok := gdb_step(history); !ok do log.error("run ranking: a finished run couldn't be recorded")
		}
	}
	best, best_ok := gdb_prepare(conn, `
		INSERT INTO run_bests(mode, map_name, revision, account_id, ticks, achieved_at)
		VALUES (?, ?, ?, ?, ?, ?)
		ON CONFLICT(mode, map_name, revision, account_id) DO UPDATE SET
			ticks = excluded.ticks, achieved_at = excluded.achieved_at
		WHERE excluded.ticks < run_bests.ticks`)
	if !best_ok || best == nil do return
	defer gdb_finalize(best)
	if !gdb_bind_text(best, 1, mode) || !gdb_bind_text(best, 2, map_name) ||
	   !gdb_bind_i64(best, 3, i64(revision)) || !gdb_bind_i64(best, 4, player.account_id) ||
	   !gdb_bind_i64(best, 5, i64(finish.ticks)) || !gdb_bind_i64(best, 6, now) {
		return
	}
	if _, ok := gdb_step(best); !ok do log.error("run ranking: a personal best couldn't be saved")
}
