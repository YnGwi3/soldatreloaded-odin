package server

import "core:os"
import "core:testing"
import "core:time"

import game "../../core/game"
import net "../../core/network"
import res "../../core/resources"

LOBBY_SSF3_PORT :: 40066

// The public lobby keeps the gather queue and its deathmatch, and also hosts Super
// Soldat Mates while the queue is idle.
@(test)
public_lobby_allows_ssf3 :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_lobby_ssf3_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	testing.expect(t, gtest_seed_account(&db, "Fighter", "ssf3token", 1000, now) != 0)
	gather_db_close(&db)

	config: res.Server_Config
	config = res.DEFAULT_SERVER_CONFIG
	config.server.port = LOBBY_SSF3_PORT
	config.server.hostname = "Lobby SSF3 test"
	config.server.rcon = false
	config.lobby.public = false
	sv := new(Server)
	ok := server_init(sv, Options{
		config = &config, data_dir = game.DATA_DIR, first_map = "Arena",
		weapons = res.GATHER_WEAPONS, lobby = true, deathmatch = true,
		time_limit_minutes = 10, gather_db = db_path,
	})
	testing.expect(t, ok)
	if !ok do return
	defer free(sv)
	defer server_destroy(sv)

	c := new(GTest_Client)
	clients := make([]^GTest_Client, 1, context.temp_allocator)
	clients[0] = c
	testing.expect(t, gtest_open(c, "Fighter", "ssf3token", LOBBY_SSF3_PORT))
	defer free(c)
	defer if c.link.host != nil do net.net_close(&c.link)
	for _ in 0 ..< 180 {
		gtest_pump(sv, clients, 1)
		if c.welcomed && c.has_ssf3_state && c.has_state do break
	}
	testing.expect(t, c.welcomed && c.has_ssf3_state, "the lobby sends its SSF3 state")
	testing.expect(t, c.has_state, "the lobby still has its gather queue state")
	testing.expect(t, !c.ssf3_state.active, "SSF3 starts inactive")

	gtest_ssf3_action(c, .Join, .Ryu)
	for _ in 0 ..< 120 {
		gtest_pump(sv, clients, 1)
		if c.has_ssf3_state && c.ssf3_state.active do break
	}
	testing.expect(t, sv.gather.ssf3.active, "the public lobby starts SSF3")
	testing.expect(t, c.ssf3_state.active, "the client hears SSF3 become active")
}
