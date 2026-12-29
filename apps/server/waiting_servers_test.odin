package server

import "core:os"
import "core:testing"
import "core:time"

import game "../../core/game"
import net "../../core/network"
import res "../../core/resources"

SSM_SERVER_TEST_PORT :: 40110
GATHER_QUEUE_ONLY_TEST_PORT :: 40111
PUBLIC_DEATHMATCH_TEST_PORT :: 40112

// A dedicated Super Soldat Mates server: accounts only, no gather queue or state,
// auto-join on Hello, and an empty waiting lobby that stays joinable after the last
// player leaves the SSM screen.
@(test)
dedicated_ssm_server_auto_joins_and_keeps_lobby :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_ssm_server_test")
	defer os.remove_all(dir)
	if !db_ok do return
	now := i64(time.to_unix_seconds(time.now()))
	testing.expect(t, gtest_seed_account(&db, "Fighter", "ssm-token", 1000, now) != 0)
	gather_db_close(&db)

	config := res.DEFAULT_SERVER_CONFIG
	config.server.port = SSM_SERVER_TEST_PORT
	config.server.hostname = "SSM server test"
	config.server.rcon = false
	config.lobby.public = false
	sv := new(Server)
	ok := server_init(sv, Options{
		config = &config, data_dir = game.DATA_DIR, first_map = "Arena",
		weapons = res.GATHER_WEAPONS, ssm = true, gather_db = db_path,
	})
	testing.expect(t, ok, "the dedicated SSM server starts")
	if !ok do return
	defer free(sv)
	defer server_destroy(sv)
	testing.expect(t, sv.gather.enabled && sv.gather.ssm_only, "the server runs the dedicated SSM subsystem")
	testing.expect(t, !sv.gather.waiting_games, "the dedicated SSM server has no gather waiting games")

	info: net.Server_Info
	server_query_info(sv, &info)
	testing.expect_value(t, info.mode, u8(net.QUERY_MODE_SSM))

	// Guests have no SSM account and are refused before joining.
	guest := new(GTest_Client)
	defer free(guest)
	defer if guest.link.host != nil do net.net_close(&guest.link)
	testing.expect(t, gtest_open(guest, "Guest", "", SSM_SERVER_TEST_PORT))
	guest_live := make([]^GTest_Client, 1, context.temp_allocator)
	guest_live[0] = guest
	for _ in 0 ..< 180 {
		gtest_pump(sv, guest_live, 1)
		if guest.denied do break
	}
	testing.expect(t, guest.denied && !guest.welcomed, "the SSM server refuses a guest")

	// A signed-in player is put straight into SSM and receives no gather state or pool.
	c := new(GTest_Client)
	defer free(c)
	defer if c.link.host != nil do net.net_close(&c.link)
	testing.expect(t, gtest_open(c, "Fighter", "ssm-token", SSM_SERVER_TEST_PORT))
	live := make([]^GTest_Client, 1, context.temp_allocator)
	live[0] = c
	for _ in 0 ..< 180 {
		gtest_pump(sv, live, 1)
		if c.welcomed && c.has_ssm_state && c.ssm_state.active do break
	}
	testing.expect(t, c.welcomed, "the signed-in player is welcomed")
	testing.expect(t, !c.has_state && !c.has_pool, "the dedicated SSM server sends no gather queue state or pool")
	testing.expect(t, sv.gather.ssm.active && sv.gather.ssm.champion.slot == u8(c.slot), "joining the server makes the player the SSM champion")
	testing.expect(t, c.has_ssm_state && c.ssm_state.active, "the client hears the active SSM state")
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Idle)

	// Gather queue actions are refused even though the DB and account are present.
	gtest_action(c, .Join_Queue, 0)
	gtest_pump(sv, live, 10)
	testing.expect(t, !sv.gather.active && sv.gather.queue_count == 0, "the SSM server has no gather queue")
	testing.expect(t, gtest_chat_text_has(c, "hosts Super Soldat Mates only"), "a queue action is told this is an SSM-only server")

	// Leaving the SSM screen keeps an empty waiting lobby active, so it is joinable again.
	gtest_ssm_action(c, .Leave, .Ryu)
	for _ in 0 ..< 120 {
		gtest_pump(sv, live, 1)
		if sv.gather.ssm.active && sv.gather.ssm.phase == .Waiting && sv.gather.ssm.roster_count == 0 do break
	}
	testing.expect(t, sv.gather.ssm.active && sv.gather.ssm.phase == .Waiting && sv.gather.ssm.roster_count == 0, "the dedicated SSM server keeps an empty waiting lobby")
	for _ in 0 ..< 20 {
		gtest_pump(sv, live, 1)
		if c.has_ssm_state && c.ssm_state.active && c.ssm_state.roster_count == 0 do break
	}
	testing.expect(t, c.ssm_state.active, "the client still sees the waiting SSM state after leaving")

	gtest_ssm_action(c, .Join, .Ryu)
	for _ in 0 ..< 120 {
		gtest_pump(sv, live, 1)
		if sv.gather.ssm.roster_count == 1 do break
	}
	testing.expect(t, sv.gather.ssm.roster_count == 1 && sv.gather.ssm.champion.slot == u8(c.slot), "the player can rejoin the empty SSM lobby")
}

// The deployed standalone gather server has no in-gather waiting deathmatch or SSM; the
// public gather queue and its state still work.
@(test)
standalone_gather_has_no_waiting_games_but_queues :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_gather_queue_only_test")
	defer os.remove_all(dir)
	if !db_ok do return
	now := i64(time.to_unix_seconds(time.now()))
	testing.expect(t, gtest_seed_account(&db, "Queued", "queue-token", 1000, now) != 0)
	gather_db_close(&db)

	config := res.DEFAULT_SERVER_CONFIG
	config.server.port = GATHER_QUEUE_ONLY_TEST_PORT
	config.server.hostname = "Gather queue only test"
	config.server.rcon = false
	config.lobby.public = false
	sv := new(Server)
	ok := server_init(sv, Options{
		config = &config, data_dir = game.DATA_DIR, first_map = "ctf_Guardian",
		weapons = res.GATHER_WEAPONS, gather = true, gather_db = db_path,
	})
	testing.expect(t, ok, "the standalone gather server starts")
	if !ok do return
	defer free(sv)
	defer server_destroy(sv)
	testing.expect(t, sv.gather.enabled && !sv.gather.waiting_games, "standalone gathers default to no in-gather waiting games")

	c := new(GTest_Client)
	defer free(c)
	defer if c.link.host != nil do net.net_close(&c.link)
	testing.expect(t, gtest_open(c, "Queued", "queue-token", GATHER_QUEUE_ONLY_TEST_PORT))
	live := make([]^GTest_Client, 1, context.temp_allocator)
	live[0] = c
	for _ in 0 ..< 180 {
		gtest_pump(sv, live, 1)
		if c.welcomed && c.has_state && c.has_pool do break
	}
	testing.expect(t, c.welcomed && c.has_state && c.has_pool, "the client gets the gather queue state and map pool")
	testing.expect(t, !c.has_ssm_state, "the gather server no longer sends the local SSM state")

	gtest_ssm_action(c, .Join, .Ryu)
	gtest_action(c, .Join_Deathmatch, 0)
	gtest_pump(sv, live, 20)
	testing.expect(t, !sv.gather.ssm.active, "the gather server no longer starts local SSM")
	testing.expect(t, !sv.players[c.slot].dm_joined, "the gather server no longer starts the local waiting deathmatch")
	testing.expect(t, gtest_chat_text_has(c, "has its own server now"), "a local SSM action is told to use its server")
	testing.expect(t, gtest_chat_text_has(c, "no longer has a waiting-room deathmatch"), "a local deathmatch action is told to use the dedicated server")

	gtest_action(c, .Join_Queue, 0)
	for _ in 0 ..< 60 {
		gtest_pump(sv, live, 1)
		if sv.gather.queue_count == 1 do break
	}
	testing.expect_value(t, sv.gather.queue_count, 1)
	testing.expect(t, sv.gather.phase == .Idle && !sv.gather.active, "the public gather queue still works without the waiting games")
}

// A pure public deathmatch server (the dedicated waiting Deathmatch container) places
// every joiner on the free-for-all team; alpha/bravo selection is refused.
@(test)
public_deathmatch_is_free_for_all :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_public_deathmatch_test")
	defer os.remove_all(dir)
	if !db_ok do return
	now := i64(time.to_unix_seconds(time.now()))
	testing.expect(t, gtest_seed_account(&db, "Duelist", "duel-token", 1000, now) != 0)
	gather_db_close(&db)

	config := res.DEFAULT_SERVER_CONFIG
	config.server.port = PUBLIC_DEATHMATCH_TEST_PORT
	config.server.hostname = "Public deathmatch test"
	config.server.rcon = false
	config.lobby.public = false
	sv := new(Server)
	ok := server_init(sv, Options{
		config = &config, data_dir = game.DATA_DIR, first_map = "Arena",
		weapons = res.GATHER_WEAPONS, stats = true, deathmatch = true,
		time_limit_minutes = 10, maps = []string{"Arena", "Arena2", "Arena3", "Rok", "Jungle"},
		gather_db = db_path,
	})
	testing.expect(t, ok, "the public deathmatch server starts")
	if !ok do return
	defer free(sv)
	defer server_destroy(sv)
	testing.expect(t, sv.game.round.time_left > 10 * 60 * game.TICK_RATE - 120, "the dedicated server uses its configured ten-minute deathmatch clock")

	info: net.Server_Info
	server_query_info(sv, &info)
	testing.expect_value(t, info.mode, u8(net.QUERY_MODE_DEATHMATCH))

	clients: [2]^GTest_Client
	names := [2]string{"Duelist", "Guest"}
	tokens := [2]string{"duel-token", ""}
	for i in 0 ..< 2 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], PUBLIC_DEATHMATCH_TEST_PORT), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([]^GTest_Client, len(clients), context.temp_allocator)
	copy(live, clients[:])
	for _ in 0 ..< 180 {
		ready := true
		for c in clients do ready = ready && c.welcomed
		if ready do break
		gtest_pump(sv, live, 1)
	}
	for c in clients {
		testing.expect(t, c.welcomed, "a player joins the public deathmatch")
		player := &sv.players[c.slot]
		soldier := &sv.game.world.soldiers[c.slot]
		testing.expect(t, player.chose_team && player.team == .None, "the joiner is placed on the free-for-all team")
		testing.expect(t, soldier.active && soldier.team == .None, "the joiner's soldier is active without a team choice")
	}

	// Team selection is refused and the player stays on the free-for-all team.
	gtest_say(clients[0], "/team 2")
	gtest_pump(sv, live, 20)
	testing.expect_value(t, sv.players[clients[0].slot].team, res.Team.None)
	testing.expect(t, gtest_chat_text_has(clients[0], "everyone plays for themselves"), "the team command is refused in a deathmatch")
}
