package server

import sa "core:container/small_array"
import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"

import "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"

RUN_COMMANDS_TEST_PORT :: 40082

run_test_seed_best :: proc(t: ^testing.T, sv: ^Server, account_id: i64, mode, map_name: string, revision: i32, ticks: i32, at: i64) {
	stmt, prepared := gdb_prepare(sv.gather.db.conn, `
		INSERT INTO run_bests(mode, map_name, revision, account_id, ticks, achieved_at)
		VALUES (?, ?, ?, ?, ?, ?)`)
	if !prepared || stmt == nil {
		testing.expect(t, false, "insert a run best: prepare failed")
		return
	}
	defer gdb_finalize(stmt)
	if !gdb_bind_text(stmt, 1, mode) || !gdb_bind_text(stmt, 2, map_name) ||
	   !gdb_bind_i64(stmt, 3, i64(revision)) || !gdb_bind_i64(stmt, 4, account_id) ||
	   !gdb_bind_i64(stmt, 5, i64(ticks)) || !gdb_bind_i64(stmt, 6, at) {
		testing.expect(t, false, "insert a run best: bind failed")
		return
	}
	if _, ok := gdb_step(stmt); !ok do testing.expect(t, false, "insert a run best: step failed")
}

run_test_chat_has :: proc(c: ^GTest_Client, want: string) -> bool {
	for i in 0 ..< sa.len(c.chat_lines) {
		line := sa.get(c.chat_lines, i)
		if strings.contains(utils.short_string_text(&line.text), want) do return true
	}
	return false
}

// The server turns a client run reload's owned self-kill button into its own suicide
// request, and clears it so it cannot fire again on the next tick.
@(test)
run_reload_suicide_is_taken_from_client_controls :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	sv := new(Server)
	defer free(sv)
	settings := game.DEFAULT_GAME_SETTINGS
	settings.mode = .Run
	sv.game = new(game.Game)
	defer {
		game.game_destroy(sv.game)
		free(sv.game)
	}
	testing.expect(t, game.game_init(sv.game, settings, authority = true))
	testing.expect(t, game.game_start_round(sv.game, "ctf_Guardian", seed = 7))
	sv.streams = new([MAX_PLAYERS]net.Server_Stream)
	defer free(sv.streams)
	sv.players[0].joined = true
	game.soldier_place(sv.game, 0, .Alpha, remote = true)
	soldier := &sv.game.world.soldiers[0]
	soldier.controls.buttons = {.Suicide}
	commands: [MAX_PLAYERS]game.Command
	line_commands(sv, &commands)
	asked, set := sv.suicides[0].?
	testing.expect(t, set && !asked.brutal && !asked.full_wave, "the server queues the run retry death on the wave running")
	testing.expect(t, .Suicide not_in soldier.controls.buttons, "the retry button is taken once")
	testing.expect_value(t, run_mode_label("rope"), "rope-mode")
}

// The run chat commands: !top reads the active route's five fastest accounts, !maps
// lists the mode's maps, and !vote starts a map vote with the starter's yes counted.
@(test)
run_chat_commands_top_maps_and_vote :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	_, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_run_commands_test")
	if !db_ok do return
	defer gather_db_close(&db)
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	config := res.DEFAULT_SERVER_CONFIG
	config.server.port = RUN_COMMANDS_TEST_PORT
	config.server.hostname = "Run commands test"
	config.server.rcon = false
	config.lobby.public = false
	sv := new(Server)
	ok := server_init(sv, Options{
		config = &config, data_dir = game.DATA_DIR, first_map = "ctf_Guardian",
		weapons = res.GATHER_WEAPONS, run = true, gather_db = db_path,
	})
	testing.expectf(t, ok, "the run server starts")
	if !ok do return
	defer free(sv)
	defer server_destroy(sv)

	now := i64(time.to_unix_seconds(time.now()))
	names := [6]string{"Alice", "Bob", "Cara", "Dan", "Eve", "Frank"}
	ticks := [6]i32{1000, 1100, 1200, 1300, 1400, 1500}
	revision := sv.game.run.route.revision
	map_name := utils.short_string_text(&sv.map_name)
	for name, i in names {
		id := gtest_seed_account(&sv.gather.db, name, fmt.tprintf("runct%d", i), 1000, now)
		testing.expectf(t, id != 0, "seed %s", name)
		run_test_seed_best(t, sv, id, "run", map_name, revision, ticks[i], now + i64(i))
	}

	c := new(GTest_Client)
	defer free(c)
	defer if c.link.host != nil do net.net_close(&c.link)
	testing.expect(t, gtest_open(c, "Tester", "", RUN_COMMANDS_TEST_PORT), "the client connects")
	clients := [1]^GTest_Client{c}
	for _ in 0 ..< 180 {
		gtest_pump(sv, clients[:], 1)
		if c.welcomed do break
	}
	testing.expect(t, c.welcomed, "the client is welcomed")

	// !top: fastest five, in time order, with the mode and map names the site uses.
	gtest_say(c, "!top")
	gtest_pump(sv, clients[:], 3)
	testing.expect(t, run_test_chat_has(c, "Top 5 run-mode times on Guardian:"), "the top header")
	testing.expect(t, run_test_chat_has(c, "1. Alice - 16.667"), "the fastest runner")
	testing.expect(t, run_test_chat_has(c, "5. Eve - 23.333"), "the fifth-fastest runner")
	testing.expect(t, !run_test_chat_has(c, "Frank"), "the sixth runner is not shown")

	sa.clear(&c.chat_lines)
	gtest_say(c, "!maps")
	gtest_pump(sv, clients[:], 3)
	testing.expect(t, run_test_chat_has(c, "Maps: Guardian"), "the map list starts with Guardian")
	testing.expect(t, run_test_chat_has(c, "Rotten"), "the map list names Rotten")
	testing.expect(t, run_test_chat_has(c, "Blade"), "the map list names Blade")

	// !vote accepts the short map name in any case and counts the starter's own yes. One
	// human at the server passes the vote, so the round asks for that map next. The run
	// server lets the first vote start without the ordinary two-minute join wait.
	gtest_say(c, "!vote rotten")
	for _ in 0 ..< 10 {
		gtest_pump(sv, clients[:], 1)
		if utils.short_string_text(&sv.pending_map) == "ctf_Rotten" ||
		   utils.short_string_text(&sv.chosen_map) == "ctf_Rotten" {
			break
		}
	}
	testing.expectf(t, utils.short_string_text(&sv.pending_map) == "ctf_Rotten" ||
		utils.short_string_text(&sv.chosen_map) == "ctf_Rotten",
		"the map vote chose ctf_Rotten (pending %q chosen %q)",
		utils.short_string_text(&sv.pending_map), utils.short_string_text(&sv.chosen_map))
	for _ in 0 ..< 400 {
		gtest_pump(sv, clients[:], 1)
		if utils.short_string_text(&sv.map_name) == "ctf_Rotten" do break
	}
	testing.expect_value(t, utils.short_string_text(&sv.map_name), "ctf_Rotten")
}
