package server

import "core:fmt"
import "core:testing"
import "core:time"

import "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"

// A run server registers its official route revisions and saves a signed-in runner's
// best, while every finish is kept for audit. The normal server mode and map rotation
// are left as they were.
@(test)
run_server_registers_routes_and_records_best_times :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	_, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_run_rank_test")
	testing.expect(t, db_ok)
	defer gather_db_close(&db)
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	config := res.DEFAULT_SERVER_CONFIG
	config.server.port = 40080
	config.server.hostname = "Run rank test"
	config.server.rcon = false
	config.lobby.public = false
	sv := new(Server)
	defer free(sv)
	ok := server_init(sv, Options{
		config = &config, data_dir = game.DATA_DIR, weapons = res.GATHER_WEAPONS,
		run = true, gather_db = db_path,
	})
	testing.expectf(t, ok, "the run server starts")
	defer server_destroy(sv)
	testing.expect_value(t, sv.settings.mode, game.Game_Mode.Run)
	testing.expect_value(t, len(sv.maps), len(RUN_DEFAULT_MAPS))

	count, _, count_ok := gtest_scalar(&sv.gather.db,
		`SELECT COUNT(*) FROM run_routes WHERE mode = 'run' AND active = 1`, nil)
	testing.expect(t, count_ok)
	testing.expect_value(t, count, i64(len(RUN_DEFAULT_MAPS)))

	// A signed-in player on the current route.
	now := i64(time.to_unix_seconds(time.now()))
	stmt, prepared := gdb_prepare(sv.gather.db.conn, `
		INSERT INTO accounts (username, password_hash, created_at) VALUES ('Runner', 'x', ?)`)
	testing.expect(t, prepared && stmt != nil)
	testing.expect(t, gdb_bind_i64(stmt, 1, now))
	_, step_ok := gdb_step(stmt)
	testing.expect(t, step_ok)
	gdb_finalize(stmt)
	account_id := gdb_last_id(sv.gather.db.conn)

	player := &sv.players[0]
	player.joined = true
	player.account_id = account_id
	utils.short_string_set(&player.name, "Runner")
	utils.short_string_set(&player.account_name, "Runner")

	run := &sv.game.run
	run.pending[0] = game.Run_Finish{ticks = 700}
	run_after_tick(sv)
	run.pending[0] = game.Run_Finish{ticks = 800}
	run_after_tick(sv)
	run.pending[0] = game.Run_Finish{ticks = 650}
	run_after_tick(sv)
	// A text map name is written into the test's own query.
	best_ticks, _, best_read := gtest_scalar(&sv.gather.db, fmt.tprintf(`
		SELECT ticks FROM run_bests
		WHERE mode = 'run' AND map_name = '%s' AND revision = 1 AND account_id = %d`,
		utils.short_string_text(&sv.map_name), account_id), nil)
	testing.expect(t, best_read)
	testing.expect_value(t, best_ticks, i64(650))
	history, _, history_ok := gtest_scalar(&sv.gather.db,
		fmt.tprintf(`SELECT COUNT(*) FROM run_runs WHERE account_id = %d`, account_id), nil)
	testing.expect(t, history_ok)
	testing.expect_value(t, history, i64(3))

	// A newer route revision takes the active board. A server still carrying the older
	// revision must not roll it back, and its finishes are not ranked into the old board.
	map_name := utils.short_string_text(&sv.map_name)
	testing.expect(t, run_db_register_route(sv, "run", map_name, 2, now))
	testing.expect(t, run_db_register_route(sv, "run", map_name, 1, now))
	active_revision, _, active_ok := gtest_scalar(&sv.gather.db, fmt.tprintf(`
		SELECT revision FROM run_routes
		WHERE mode = 'run' AND map_name = '%s' AND active = 1`, map_name), nil)
	testing.expect(t, active_ok)
	testing.expect_value(t, active_revision, i64(2))

	run.pending[0] = game.Run_Finish{ticks = 100}
	run_after_tick(sv)
	old_ticks, _, old_ok := gtest_scalar(&sv.gather.db, fmt.tprintf(`
		SELECT ticks FROM run_bests
		WHERE mode = 'run' AND map_name = '%s' AND revision = 1 AND account_id = %d`,
		map_name, account_id), nil)
	testing.expect(t, old_ok)
	testing.expect_value(t, old_ticks, i64(650))
	history, _, history_ok = gtest_scalar(&sv.gather.db,
		fmt.tprintf(`SELECT COUNT(*) FROM run_runs WHERE account_id = %d`, account_id), nil)
	testing.expect(t, history_ok)
	testing.expect_value(t, history, i64(3))
}
