package server

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

import game "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"

LOBBY_TEST_PORT :: 40061
LOBBY_TEST_WORKER_PORT :: 40062
LOBBY_TEST_WORKER_ADDRESS :: "127.0.0.1:40062"
LOBBY_TEST_LOBBY_ADDRESS :: "127.0.0.1:40061"

@(private = "file")
lobby_test_pump :: proc(lobby_sv, worker_sv: ^Server, lobby_clients, worker_clients: []^GTest_Client, ticks: int) {
	for _ in 0 ..< ticks {
		server_pump(lobby_sv, 1.0 / f64(game.TICK_RATE))
		server_pump(worker_sv, 1.0 / f64(game.TICK_RATE))
		for c in lobby_clients do gtest_pump_client(c)
		for c in worker_clients do gtest_pump_client(c)
		time.sleep(time.Millisecond)
	}
}


// Six players queued: wait for the accept window, then all six accept. The worker gets
// the lobby's redirect only after every player has accepted.
@(private = "file")
lobby_test_accept_six :: proc(lobby_sv, worker_sv: ^Server, lobby_clients, worker_clients: []^GTest_Client, max_ticks := 600) {
	for _ in 0 ..< max_ticks {
		lobby_test_pump(lobby_sv, worker_sv, lobby_clients, worker_clients, 1)
		if lobby_sv.gather.phase == .Accept do break
	}
	if lobby_sv.gather.phase != .Accept do return
	for c in lobby_clients do gtest_action(c, .Accept_Gather, 0)
	for _ in 0 ..< 30 do lobby_test_pump(lobby_sv, worker_sv, lobby_clients, worker_clients, 1)
}

@(test)
lobby_redirects_six_to_a_worker :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_lobby_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	names := [6]string{"Alice", "Bobby", "Cara", "Dan", "Eve", "Finn"}
	tokens := [6]string{"la1", "lb2", "lc3", "ld4", "le5", "lf6"}
	ids: [6]i64
	for i in 0 ..< 6 do testing.expectf(t, gtest_seed_account(&db, names[i], tokens[i], i32(1000 + i * 10), now) != 0, "seed %s", names[i])
	gather_db_close(&db)

	worker_config: res.Server_Config
	worker_config = res.DEFAULT_SERVER_CONFIG
	worker_config.server.port = LOBBY_TEST_WORKER_PORT
	worker_config.server.hostname = "Gather worker test"
	worker_config.server.rcon = false
	worker_config.lobby.public = false
	worker_sv := new(Server)
	worker_ok := server_init(worker_sv, Options{
		config = &worker_config, data_dir = game.DATA_DIR, first_map = "Arena",
		weapons = res.GATHER_WEAPONS, gather = true, gather_db = db_path,
		gather_worker = LOBBY_TEST_WORKER_ADDRESS, gather_lobby = LOBBY_TEST_LOBBY_ADDRESS,
	})
	testing.expect(t, worker_ok, "the gather worker starts")
	if !worker_ok do return
	defer free(worker_sv)
	defer server_destroy(worker_sv)

	lobby_config: res.Server_Config
	lobby_config = res.DEFAULT_SERVER_CONFIG
	lobby_config.server.port = LOBBY_TEST_PORT
	lobby_config.server.hostname = "Public lobby test"
	lobby_config.server.rcon = false
	lobby_config.lobby.public = false
	lobby_sv := new(Server)
	rotation := []string{"Arena", "Rok"}
	lobby_ok := server_init(lobby_sv, Options{
		config = &lobby_config, data_dir = game.DATA_DIR, first_map = "Arena",
		weapons = res.GATHER_WEAPONS, lobby = true, deathmatch = true,
		time_limit_minutes = 10, maps = rotation, gather_db = db_path,
	})
	testing.expect(t, lobby_ok, "the public lobby starts")
	if !lobby_ok do return
	defer free(lobby_sv)
	defer server_destroy(lobby_sv)

	// Six players join the public lobby and queue.
	lobby_clients: [6]^GTest_Client
	for i in 0 ..< 6 {
		c := new(GTest_Client)
		lobby_clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], LOBBY_TEST_PORT), "connect %s to the lobby", names[i])
	}
	defer for c in lobby_clients do free(c)
	defer for c in lobby_clients do if c.link.host != nil do net.net_close(&c.link)
	lobby_live := make([]^GTest_Client, 6, context.temp_allocator)
	copy(lobby_live, lobby_clients[:])
	no_worker_clients := make([]^GTest_Client, 0, context.temp_allocator)
	for _ in 0 ..< 240 {
		ready := true
		for c in lobby_clients do ready = ready && c.welcomed && c.has_state
		if ready do break
		lobby_test_pump(lobby_sv, worker_sv, lobby_live, no_worker_clients, 1)
	}
	for c in lobby_clients {
		testing.expectf(t, c.welcomed && c.has_state, "%s got the lobby's gather state", c.name)
		gtest_action(c, .Join_Queue, 0)
	}
	lobby_test_accept_six(lobby_sv, worker_sv, lobby_live, no_worker_clients)
	testing.expect_value(t, lobby_sv.gather.phase, net.Gather_Phase.Idle)
	for _ in 0 ..< 600 {
		lobby_test_pump(lobby_sv, worker_sv, lobby_live, no_worker_clients, 1)
		redirected := true
		for c in lobby_clients do redirected = redirected && c.has_redirect
		if redirected && worker_sv.gather.assignment_id != 0 do break
	}
	for c in lobby_clients {
		testing.expectf(t, c.has_redirect, "%s got the redirect", c.name)
			testing.expect_value(t, utils.short_string_text(&c.redirect.address), "127.0.0.1:40062")
	}
	testing.expect_value(t, lobby_sv.gather.queue_count, 0)
	testing.expect(t, worker_sv.gather.assignment_id != 0, "the worker claimed the lobby's assignment")

	// The six reconnect to the worker with the same accounts.
	worker_clients: [6]^GTest_Client
	for i in 0 ..< 6 {
		c := new(GTest_Client)
		worker_clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], LOBBY_TEST_WORKER_PORT), "connect %s to the worker", names[i])
	}
	defer for c in worker_clients do free(c)
	defer for c in worker_clients do if c.link.host != nil do net.net_close(&c.link)
	worker_live := make([]^GTest_Client, 6, context.temp_allocator)
	copy(worker_live, worker_clients[:])
	for _ in 0 ..< 300 {
		lobby_test_pump(lobby_sv, worker_sv, lobby_live, worker_live, 1)
		ready := true
		for c in worker_clients do ready = ready && c.welcomed
		if ready && worker_sv.gather.active do break
	}
	for c in worker_clients do testing.expectf(t, c.welcomed, "%s was accepted by the worker", c.name)
	testing.expect(t, worker_sv.gather.active, "the worker started the gather once all six connected")
	testing.expect_value(t, worker_sv.gather.phase, net.Gather_Phase.Vote)
	testing.expect_value(t, worker_sv.gather.roster_count, 6)
	// A gather worker still loads every CTF map and builds the normal 15-map vote pool;
	// only the deathmatch pool excludes ctf_Ash.
	testing.expect_value(t, worker_sv.gather.all_map_count, len(GATHER_ALL_MAPS))
	testing.expect_value(t, worker_sv.gather.map_count, net.GATHER_POOL_MAX)
	testing.expect_value(t, worker_sv.gather.vote_candidates, u16((1 << net.GATHER_POOL_MAX) - 1))
	ctf_ash_available := false
	for i in 0 ..< worker_sv.gather.all_map_count {
		if utils.short_string_text(&worker_sv.gather.all_maps[i]) == "ctf_Ash" do ctf_ash_available = true
	}
	testing.expect(t, ctf_ash_available, "ctf_Ash is still available to gather map votes")
	ctf_in_pool := false
	for i in 0 ..< worker_sv.gather.map_count {
		if strings.has_prefix(utils.short_string_text(&worker_sv.gather.maps[i]), "ctf_") do ctf_in_pool = true
	}
	testing.expect(t, ctf_in_pool, "the gather vote pool contains CTF maps")
	alpha, bravo := 0, 0
	for i in 0 ..< worker_sv.gather.roster_count {
		switch worker_sv.gather.series_teams[worker_sv.gather.roster[i]] {
		case .Alpha: alpha += 1
		case .Bravo: bravo += 1
		case .None, .Draw:
		}
	}
	testing.expect_value(t, alpha, 3)
	testing.expect_value(t, bravo, 3)
	_, state_text, text_ok := gtest_scalar(&worker_sv.gather.db, "SELECT state FROM gather_assignments WHERE id = ?", {worker_sv.gather.assignment_id})
	testing.expect(t, text_ok)
	testing.expect_value(t, state_text, "active")
	matches, _, matches_ok := gtest_scalar(&worker_sv.gather.db, "SELECT COUNT(*) FROM matches", nil)
	testing.expect(t, matches_ok)
	testing.expect_value(t, matches, i64(1))
	// The lobby recorded the six accounts in roster order, teams 3+3.
	assigned, _, assigned_ok := gtest_scalar(&worker_sv.gather.db, "SELECT COUNT(*) FROM gather_assignments WHERE captain_mask != 0", nil)
	testing.expect(t, assigned_ok)
	testing.expect_value(t, assigned, i64(1))

	// The 45-second pre-start deadline must not void an active match when a player
	// reconnects. A non-assigned account is still refused, and the assignment survives.
	worker_sv.gather.assignment_expires_at = i64(time.to_unix_seconds(time.now())) - 1
	for i in 0 ..< 6 {
		reconnecting_id := worker_sv.players[worker_sv.gather.roster[i]].account_id
		testing.expect(t, gather_worker_login_allowed(worker_sv, reconnecting_id), "an assigned account may reconnect while the match is active")
	}
	testing.expect(t, !gather_worker_login_allowed(worker_sv, 999999), "a stranger is still refused")
	testing.expect(t, worker_sv.gather.assignment_id != 0, "the assignment survives a reconnect")
	_, still_active, still_ok := gtest_scalar(&worker_sv.gather.db, "SELECT state FROM gather_assignments WHERE id = ?", {worker_sv.gather.assignment_id})
	testing.expect(t, still_ok)
	testing.expect_value(t, still_active, "active")

	// Ending the match sends the six back to the public lobby and frees the worker.
	gather_abort(worker_sv, "test finished")
	for _ in 0 ..< 120 do lobby_test_pump(lobby_sv, worker_sv, lobby_live, worker_live, 1)
	for c in worker_clients {
		testing.expectf(t, c.has_redirect, "%s got the return redirect", c.name)
		testing.expect_value(t, utils.short_string_text(&c.redirect.address), "127.0.0.1:40061")
	}
	_, done_text, done_ok := gtest_scalar(&worker_sv.gather.db, "SELECT state FROM gather_assignments ORDER BY id DESC LIMIT 1", nil)
	testing.expect(t, done_ok)
	testing.expect_value(t, done_text, "done")
	stmt, prepared := gdb_prepare(worker_sv.gather.db.conn, "SELECT state FROM gather_workers WHERE address = ?")
	testing.expect(t, prepared && stmt != nil)
	if prepared && stmt != nil {
		testing.expect(t, gdb_bind_text(stmt, 1, LOBBY_TEST_WORKER_ADDRESS))
		if row, ok := gdb_step(stmt); row && ok {
			testing.expect_value(t, gdb_col_text(stmt, 0), "idle")
		} else {
			testing.expect(t, false, "the worker row is missing after the match")
		}
		gdb_finalize(stmt)
	}
	_ = ids
}

LOBBY_WAIT_PORT :: 40063
LOBBY_WAIT_WORKER_PORT :: 40064
LOBBY_QUEUE_ONLY_PORT :: 40065

// JOIN PUBLIC GATHER connects with queue_only: it is not added to the lobby deathmatch
// until it asks to, while a direct public-server join enters and respawns at once.
@(test)
lobby_queue_only_join_stays_out_of_deathmatch :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_lobby_queue_only_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	testing.expect(t, gtest_seed_account(&db, "Queued", "q1", 1000, now) != 0)
	testing.expect(t, gtest_seed_account(&db, "Direct", "q2", 1000, now) != 0)
	gather_db_close(&db)

	lobby_config: res.Server_Config
	lobby_config = res.DEFAULT_SERVER_CONFIG
	lobby_config.server.port = LOBBY_QUEUE_ONLY_PORT
	lobby_config.server.hostname = "Gather Lobby Deathmatch test"
	lobby_config.server.rcon = false
	lobby_config.lobby.public = false
	lobby_sv := new(Server)
	lobby_ok := server_init(lobby_sv, Options{
		config = &lobby_config, data_dir = game.DATA_DIR, first_map = "Arena",
		weapons = res.GATHER_WEAPONS, lobby = true, deathmatch = true,
		time_limit_minutes = 10, gather_db = db_path,
	})
	testing.expect(t, lobby_ok, "the lobby starts")
	if !lobby_ok do return
	defer free(lobby_sv)
	defer server_destroy(lobby_sv)

	queued := new(GTest_Client)
	defer free(queued)
	testing.expect(t, gtest_open(queued, "Queued", "q1", LOBBY_QUEUE_ONLY_PORT))
	queued.queue_only = true
	defer if queued.link.host != nil do net.net_close(&queued.link)
	direct := new(GTest_Client)
	defer free(direct)
	testing.expect(t, gtest_open(direct, "Direct", "q2", LOBBY_QUEUE_ONLY_PORT))
	defer if direct.link.host != nil do net.net_close(&direct.link)
	live := make([]^GTest_Client, 2, context.temp_allocator)
	live[0], live[1] = queued, direct
	for _ in 0 ..< 180 {
		gtest_pump(lobby_sv, live, 1)
		if queued.welcomed && queued.has_state && direct.welcomed && direct.has_state do break
	}
	testing.expect(t, queued.welcomed && direct.welcomed, "both joined")
	testing.expect(t, !queued.state.dm_joined, "the queue-only connection is not in the deathmatch")
	testing.expect(t, !lobby_sv.players[queued.slot].dm_joined, "the queue-only player is not dm_joined")
	queued_soldier := &lobby_sv.game.world.soldiers[queued.slot]
	testing.expect(t, queued_soldier.team == .Spectator && queued_soldier.vitals.dead, "the queue-only soldier stays out of the map")

	testing.expect(t, direct.state.dm_joined, "the direct public-server join is in the deathmatch")
	testing.expect(t, lobby_sv.players[direct.slot].dm_joined, "the direct join is dm_joined")
	testing.expect_value(t, lobby_sv.players[direct.slot].team, res.Team.None)
	testing.expect(t, lobby_sv.game.world.soldiers[direct.slot].active && !lobby_sv.game.world.soldiers[direct.slot].vitals.dead,
		"the direct join respawns in the deathmatch")

	// The state carries the queue's player names for the bar.
	gtest_action(queued, .Join_Queue, 0)
	for _ in 0 ..< 20 {
		gtest_pump(lobby_sv, live, 1)
		if queued.state.queue_count == 1 do break
	}
	testing.expect_value(t, queued.state.queue_count, u8(1))
	testing.expect_value(t, utils.short_string_text(&queued.state.queue_names[0]), "Queued")

	// The queue-only player still enters the deathmatch when they press JOIN DEATHMATCH.
	gtest_action(queued, .Join_Deathmatch, 0)
	for _ in 0 ..< 20 {
		gtest_pump(lobby_sv, live, 1)
		if queued.state.dm_joined && lobby_sv.game.world.soldiers[queued.slot].active do break
	}
	testing.expect(t, queued.state.dm_joined, "JOIN DEATHMATCH adds the queue-only player")
	testing.expect(t, lobby_sv.game.world.soldiers[queued.slot].active && !lobby_sv.game.world.soldiers[queued.slot].vitals.dead,
		"JOIN DEATHMATCH respawns the queue-only player")
}

// The public lobby keeps a full queue until a gather worker appears, then hands it over.
@(test)
lobby_queue_waits_for_a_worker :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_lobby_wait_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	names := [6]string{"A", "B", "C", "D", "E", "F"}
	tokens := [6]string{"wa", "wb", "wc", "wd", "we", "wf"}
	for i in 0 ..< 6 do testing.expectf(t, gtest_seed_account(&db, names[i], tokens[i], 1000, now) != 0, "seed %s", names[i])
	gather_db_close(&db)

	lobby_config: res.Server_Config
	lobby_config = res.DEFAULT_SERVER_CONFIG
	lobby_config.server.port = LOBBY_WAIT_PORT
	lobby_config.server.hostname = "Waiting lobby test"
	lobby_config.server.rcon = false
	lobby_config.lobby.public = false
	lobby_sv := new(Server)
	lobby_ok := server_init(lobby_sv, Options{
		config = &lobby_config, data_dir = game.DATA_DIR, first_map = "Arena",
		weapons = res.GATHER_WEAPONS, lobby = true, deathmatch = true,
		time_limit_minutes = 10, gather_db = db_path,
	})
	testing.expect(t, lobby_ok, "the public lobby starts without workers")
	if !lobby_ok do return
	defer free(lobby_sv)
	defer server_destroy(lobby_sv)

	clients: [6]^GTest_Client
	for i in 0 ..< 6 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], LOBBY_WAIT_PORT), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([]^GTest_Client, 6, context.temp_allocator)
	copy(live, clients[:])
	for _ in 0 ..< 180 {
		ready := true
		for c in clients do ready = ready && c.welcomed && c.has_state
		if ready do break
		gtest_pump(lobby_sv, live, 1)
	}
	for c in clients do gtest_action(c, .Join_Queue, 0)
	for _ in 0 ..< 30 do gtest_pump(lobby_sv, live, 1)
	testing.expect_value(t, lobby_sv.gather.queue_count, 6)
	lobby_sv.gather.lobby_retry_at = 0
	for _ in 0 ..< 10 do gtest_pump(lobby_sv, live, 1)
	testing.expect(t, lobby_sv.gather.lobby_wait_told, "the lobby says it is waiting for a worker")
	offers, _, offers_ok := gtest_scalar(&lobby_sv.gather.db, "SELECT COUNT(*) FROM gather_assignments", nil)
	testing.expect(t, offers_ok)
	testing.expect_value(t, offers, i64(0))

	// With no worker there is no redirect yet.
	for c in clients do testing.expect(t, !c.has_redirect, "no redirect before a worker exists")

	worker_config: res.Server_Config
	worker_config = res.DEFAULT_SERVER_CONFIG
	worker_config.server.port = LOBBY_WAIT_WORKER_PORT
	worker_config.server.hostname = "Late gather worker"
	worker_config.server.rcon = false
	worker_config.lobby.public = false
	worker_sv := new(Server)
	worker_ok := server_init(worker_sv, Options{
		config = &worker_config, data_dir = game.DATA_DIR, first_map = "Arena",
		weapons = res.GATHER_WEAPONS, gather = true, gather_db = db_path,
		gather_worker = "127.0.0.1:40064", gather_lobby = "127.0.0.1:40063",
	})
	testing.expect(t, worker_ok, "a gather worker starts later")
	if !worker_ok do return
	defer free(worker_sv)
	defer server_destroy(worker_sv)

	no_worker_clients := make([]^GTest_Client, 0, context.temp_allocator)
	lobby_test_accept_six(lobby_sv, worker_sv, live, no_worker_clients)
	for _ in 0 ..< 600 {
		lobby_test_pump(lobby_sv, worker_sv, live, no_worker_clients, 1)
		redirected := true
		for c in clients do redirected = redirected && c.has_redirect
		if redirected do break
	}
	for c in clients {
		testing.expectf(t, c.has_redirect, "%s got the redirect once the worker appeared", c.name)
		testing.expect_value(t, utils.short_string_text(&c.redirect.address), "127.0.0.1:40064")
	}
	testing.expect_value(t, lobby_sv.gather.queue_count, 0)
	offers, _, offers_ok = gtest_scalar(&worker_sv.gather.db, "SELECT COUNT(*) FROM gather_assignments", nil)
	testing.expect(t, offers_ok)
	testing.expect_value(t, offers, i64(1))
}

LOBBY_RECONNECT_PORT :: 40067

LOBBY_COOLDOWN_PORT :: 40069
LOBBY_COOLDOWN_WORKER_PORT :: 40070

// A queued player who lets the 20-second accept window run out is removed from the queue
// and put on a 30-second cooldown before they can queue again (and reconnecting to the
// same account doesn't clear it); once it expires they can queue again.
@(test)
lobby_accept_timeout_penalty_cooldown :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_lobby_cooldown_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	names := [6]string{"Ace", "Bolt", "Chip", "Dune", "Echo", "Flint"}
	tokens := [6]string{"ca1", "cb2", "cc3", "cd4", "ce5", "cf6"}
	for i in 0 ..< 6 do testing.expectf(t, gtest_seed_account(&db, names[i], tokens[i], 1000, now) != 0, "seed %s", names[i])
	gather_db_close(&db)

	worker_config: res.Server_Config
	worker_config = res.DEFAULT_SERVER_CONFIG
	worker_config.server.port = LOBBY_COOLDOWN_WORKER_PORT
	worker_config.server.hostname = "Gather cooldown worker"
	worker_config.server.rcon = false
	worker_config.lobby.public = false
	worker_sv := new(Server)
	worker_ok := server_init(worker_sv, Options{
		config = &worker_config, data_dir = game.DATA_DIR, first_map = "Arena",
		weapons = res.GATHER_WEAPONS, gather = true, gather_db = db_path,
		gather_worker = "127.0.0.1:40070", gather_lobby = "127.0.0.1:40069",
	})
	testing.expect(t, worker_ok, "the gather worker starts")
	if !worker_ok do return
	defer free(worker_sv)
	defer server_destroy(worker_sv)

	lobby_config: res.Server_Config
	lobby_config = res.DEFAULT_SERVER_CONFIG
	lobby_config.server.port = LOBBY_COOLDOWN_PORT
	lobby_config.server.hostname = "Gather cooldown lobby"
	lobby_config.server.rcon = false
	lobby_config.lobby.public = false
	lobby_sv := new(Server)
	rotation := []string{"Arena", "Rok"}
	lobby_ok := server_init(lobby_sv, Options{
		config = &lobby_config, data_dir = game.DATA_DIR, first_map = "Arena",
		weapons = res.GATHER_WEAPONS, lobby = true, deathmatch = true,
		time_limit_minutes = 10, maps = rotation, gather_db = db_path,
	})
	testing.expect(t, lobby_ok, "the lobby starts")
	if !lobby_ok do return
	defer free(lobby_sv)
	defer server_destroy(lobby_sv)

	clients: [6]^GTest_Client
	for i in 0 ..< 6 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], LOBBY_COOLDOWN_PORT), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([]^GTest_Client, 6, context.temp_allocator)
	copy(live, clients[:])
	for _ in 0 ..< 240 {
		ready := true
		for c in clients do ready = ready && c.welcomed && c.has_state
		if ready do break
		lobby_test_pump(lobby_sv, worker_sv, live, nil, 1)
	}
	for c in clients do gtest_action(c, .Join_Queue, 0)
	for _ in 0 ..< 120 {
		lobby_test_pump(lobby_sv, worker_sv, live, nil, 1)
		if lobby_sv.gather.phase == .Accept do break
	}
	testing.expect_value(t, lobby_sv.gather.phase, net.Gather_Phase.Accept)

	// Five accept; Flint lets the window run out.
	for i in 0 ..< 5 do gtest_action(clients[i], .Accept_Gather, 0)
	flint := clients[5]
	flint_slot := flint.slot
	for _ in 0 ..< GATHER_ACCEPT_SECONDS * game.TICK_RATE + 60 {
		lobby_test_pump(lobby_sv, worker_sv, live, nil, 1)
		if lobby_sv.gather.phase == .Idle do break
	}
	testing.expect_value(t, lobby_sv.gather.phase, net.Gather_Phase.Idle)
	testing.expect(t, !lobby_sv.players[flint_slot].gather_queued, "the player who didn't accept left the queue")
	testing.expect_value(t, lobby_sv.gather.queue_count, 5)
	testing.expectf(t, gather_accept_cooldown_left(lobby_sv, flint_slot) > 0, "Flint is on cooldown")
	testing.expectf(t, gather_accept_cooldown_left(lobby_sv, flint_slot) <= GATHER_ACCEPT_COOLDOWN_SECONDS, "the cooldown is at most 30 seconds")

	// Immediately queueing again is refused, with how long is left.
	gtest_action(flint, .Join_Queue, 0)
	for _ in 0 ..< 6 do lobby_test_pump(lobby_sv, worker_sv, live, nil, 1)
	testing.expect(t, !lobby_sv.players[flint_slot].gather_queued, "the cooldown keeps Flint out of the queue")
	testing.expect(t, gtest_chat_text_has(flint, "You didn't accept the last gather in time"), "Flint is told why")

	// Reconnecting to the same account doesn't clear the cooldown.
	net.net_close(&flint.link)
	for _ in 0 ..< 10 do lobby_test_pump(lobby_sv, worker_sv, live[:5], nil, 1)
	rejoined := new(GTest_Client)
	defer free(rejoined)
	connecting := []^GTest_Client{rejoined}
	testing.expect(t, gtest_open(rejoined, names[5], tokens[5], LOBBY_COOLDOWN_PORT), "Flint reconnects")
	defer if rejoined.link.host != nil do net.net_close(&rejoined.link)
	for _ in 0 ..< 120 {
		lobby_test_pump(lobby_sv, worker_sv, connecting, nil, 1)
		if rejoined.welcomed && rejoined.has_state do break
	}
	gtest_action(rejoined, .Join_Queue, 0)
	for _ in 0 ..< 6 do lobby_test_pump(lobby_sv, worker_sv, connecting, nil, 1)
	testing.expect(t, !lobby_sv.players[rejoined.slot].gather_queued, "reconnecting doesn't escape the cooldown")
	testing.expect(t, gtest_chat_text_has(rejoined, "You didn't accept the last gather in time"), "the reconnected player is told too")

	// Once the 30 seconds have passed, queueing works again.
	for &c in lobby_sv.gather.accept_cooldowns {
		if c.account_id == lobby_sv.players[rejoined.slot].account_id do c.until = lobby_sv.ticks
	}
	gtest_action(rejoined, .Join_Queue, 0)
	for _ in 0 ..< 8 do lobby_test_pump(lobby_sv, worker_sv, connecting, nil, 1)
	testing.expect(t, lobby_sv.players[rejoined.slot].gather_queued, "the player can queue again after the cooldown")
}

// A player who still belongs to an active assignment and reconnects to the public lobby
// is immediately sent back to the gather worker (reclaiming their reserved seat).
@(test)
lobby_redirects_reconnecting_gather_player :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_lobby_reconnect_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	account_id := gtest_seed_account(&db, "Reconnector", "reconnecttoken", 1000, now)
	testing.expect(t, account_id != 0)
	worker_address := "127.0.0.1:40068"
	insert_worker := fmt.tprintf(`INSERT INTO gather_workers (address, state, assignment_id, last_seen_at) VALUES ('%s', 'playing', 1, %d)`, worker_address, now)
	insert_assignment := fmt.tprintf(`INSERT INTO gather_assignments (worker_address, state, created_at, expires_at, account0, account1, account2, account3, account4, account5, captain_mask) VALUES ('%s', 'active', %d, %d, %d, 0, 0, 0, 0, 0, 0)`, worker_address, now, now+300, account_id)
	testing.expect(t, gdb_exec(db.conn, insert_worker))
	testing.expect(t, gdb_exec(db.conn, insert_assignment))
	gather_db_close(&db)

	config: res.Server_Config
	config = res.DEFAULT_SERVER_CONFIG
	config.server.port = LOBBY_RECONNECT_PORT
	config.server.hostname = "Reconnect lobby test"
	config.server.rcon = false
	config.lobby.public = false
	sv := new(Server)
	ok := server_init(sv, Options{
		config = &config, data_dir = game.DATA_DIR, first_map = "Arena",
		weapons = res.GATHER_WEAPONS, lobby = true, deathmatch = true,
		gather_db = db_path,
	})
	testing.expect(t, ok)
	if !ok do return
	defer free(sv)
	defer server_destroy(sv)

	c := new(GTest_Client)
	testing.expect(t, gtest_open(c, "Reconnector", "reconnecttoken", LOBBY_RECONNECT_PORT))
	defer free(c)
	defer if c.link.host != nil do net.net_close(&c.link)
	clients := make([]^GTest_Client, 1, context.temp_allocator)
	clients[0] = c
	for _ in 0 ..< 180 {
		gtest_pump(sv, clients, 1)
		if c.has_redirect do break
	}
	testing.expect(t, c.has_redirect, "the lobby catches the reconnect")
	testing.expect_value(t, utils.short_string_text(&c.redirect.address), "127.0.0.1:40068")
}
