package server

import "core:testing"

import "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"

// The dedicated waiting-room servers cap their joins: the third server is started with
// -maxplayers:5, over the config's default 32, and the sixth client is refused.
MAX_PLAYERS_OPTION_PORT :: 40071
MAX_PLAYERS_CONFIG_PORT :: 40072
MAX_PLAYERS_CLAMP_PORT :: 40073

@(test)
max_players_option_caps_joins :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	config: res.Server_Config
	config = res.DEFAULT_SERVER_CONFIG
	config.server.hostname = "Max players test"
	config.server.port = MAX_PLAYERS_OPTION_PORT
	config.server.rcon = false
	config.lobby.public = false

	sv := new(Server)
	ok := server_init(sv, Options{
		config = &config, data_dir = game.DATA_DIR, first_map = "Arena",
		weapons = res.GATHER_WEAPONS, deathmatch = true, max_players = 5,
	})
	testing.expect(t, ok, "the capped server starts")
	if !ok do return
	defer free(sv)
	defer server_destroy(sv)
	testing.expect_value(t, sv.max_players, u8(5))

	clients: [6]^GTest_Client
	for i in 0 ..< len(clients) {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, "Capped", "", MAX_PLAYERS_OPTION_PORT), "connect client %d", i)
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([]^GTest_Client, len(clients), context.temp_allocator)
	copy(live, clients[:])
	for _ in 0 ..< 240 {
		gtest_pump(sv, live, 1)
		welcomed, denied := 0, 0
		for c in clients {
			if c.welcomed do welcomed += 1
			if c.denied do denied += 1
		}
		if welcomed == 5 && denied == 1 do break
	}
	welcomed, denied := 0, 0
	denied_client: ^GTest_Client
	for c in clients {
		if c.welcomed do welcomed += 1
		if c.denied {
			denied += 1
			denied_client = c
		}
	}
	testing.expect_value(t, welcomed, 5)
	testing.expect_value(t, denied, 1)
	if denied_client != nil {
		testing.expect(t, !denied_client.welcomed, "the sixth client never gets a slot")
		testing.expect_value(t, utils.short_string_text(&denied_client.denial.reason), "the server is full")
	}
}

// The config's own max_players sets the cap when no option overrides it, and an
// out-of-range config value is clamped to the game's 32-slot maximum.
@(test)
max_players_config_is_read_and_clamped :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	config: res.Server_Config
	config = res.DEFAULT_SERVER_CONFIG
	config.server.hostname = "Config cap test"
	config.server.port = MAX_PLAYERS_CONFIG_PORT
	config.server.rcon = false
	config.lobby.public = false
	config.server.max_players = 5

	sv := new(Server)
	ok := server_init(sv, Options{
		config = &config, data_dir = game.DATA_DIR, first_map = "Arena",
		weapons = res.GATHER_WEAPONS, deathmatch = true,
	})
	testing.expect(t, ok, "the configured server starts")
	if ok {
		testing.expect_value(t, sv.max_players, u8(5))
		server_destroy(sv)
		free(sv)
	}

	config.server.port = MAX_PLAYERS_CLAMP_PORT
	config.server.max_players = 100
	clamped := new(Server)
	ok = server_init(clamped, Options{
		config = &config, data_dir = game.DATA_DIR, first_map = "Arena",
		weapons = res.GATHER_WEAPONS, deathmatch = true,
	})
	testing.expect(t, ok, "the clamped server starts")
	if ok {
		testing.expect_value(t, clamped.max_players, u8(game.MAX_PLAYERS))
		server_destroy(clamped)
		free(clamped)
	}
}
