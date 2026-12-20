package server

import sa "core:container/small_array"
import "core:testing"
import "core:time"

import "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"

// The public server: a deathmatch with the five-map rotation, ten-minute rounds, guest
// play allowed, and registered players' rounds recorded (weapon breakdown included).

PUBLIC_STATS_TEST_PORT :: 40060

@(test)
public_lobby_deathmatch_stats_mode :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_public_stats_test")
	_ = dir
	if !db_ok do return
	now := time.to_unix_seconds(time.now())
	alice_id := gtest_seed_account(&db, "Alice", "alice-token", 1000, now)
	bob_id := gtest_seed_account(&db, "Bob", "bob-token", 1000, now)
	testing.expect(t, alice_id != 0 && bob_id != 0, "seed the registered accounts")
	gather_db_close(&db)

	config: res.Server_Config
	config = res.DEFAULT_SERVER_CONFIG
	config.server.hostname = "Public stats test"
	config.server.port = PUBLIC_STATS_TEST_PORT
	config.server.rcon = false
	config.lobby.public = false

	sv := new(Server)
	ok := server_init(sv, Options{
		config = &config, data_dir = game.DATA_DIR, first_map = "Arena",
		weapons = res.GATHER_WEAPONS, lobby = true, deathmatch = true,
		time_limit_minutes = 10, maps = []string{"Arena", "ctf_Ash", "Arena2", "Arena3", "Rok", "Jungle"},
		gather_db = db_path,
	})
	testing.expect(t, ok, "the public lobby server starts")
	if !ok do return
	defer free(sv)
	defer server_destroy(sv)
	testing.expect(t, sv.gather.lobby && sv.gather.stats_enabled && sv.gather.enabled && !sv.gather.active, "the public lobby has the queue and stats but is not a local gather")
	testing.expect_value(t, sv.game.settings.mode, game.Game_Mode.Deathmatch)
	testing.expect_value(t, sv.game.settings.time_limit, 10 * 60 * game.TICK_RATE)
	testing.expect_value(t, len(sv.maps), 5)
	rotation := [5]string{"Arena", "Arena2", "Arena3", "Rok", "Jungle"}
	for i in 0 ..< 5 do testing.expect_value(t, sv.maps[i], rotation[i])
	testing.expect_value(t, utils.short_string_text(&sv.map_name), "Arena")

	clients: [3]^GTest_Client
	tokens := [3]string{"alice-token", "bob-token", ""}
	names := [3]string{"AliceClient", "BobClient", "Guest"}
	for i in 0 ..< 3 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], PUBLIC_STATS_TEST_PORT), "connect %d", i)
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
	for c in clients do testing.expect(t, c.welcomed, "public guest and registered clients join")
	testing.expect_value(t, sv.players[clients[0].slot].account_id, alice_id)
	testing.expect_value(t, sv.players[clients[1].slot].account_id, bob_id)
	testing.expect_value(t, sv.players[clients[2].slot].account_id, i64(0))
	testing.expect_value(t, utils.short_string_text(&sv.players[clients[0].slot].name), "Alice")

	// Registered players are counted, guests are not. Inject one AK-74 hit and kill.
	a, b := clients[0].slot, clients[1].slot
	sa.clear(&sv.game.output.events)
	sa.clear(&sv.game.output.rulings)
	sa.push_back(&sv.game.output.events, game.Fired{soldier = a, weapon = .AK74})
	sa.push_back(&sv.game.output.rulings, game.Damage{attacker = a, target = b, weapon = .AK74, amount = 70, part = 1, health_before = 100})
	sa.push_back(&sv.game.output.rulings, game.Kill{killer = a, target = b, weapon = .AK74, part = 0})
	gather_observe_tick(sv)
	testing.expect_value(t, sv.gather.dm_player_count, 2)
	round_before := sv.round
	sv.game.round.time_left = 2
	for _ in 0 ..< game.ROUND_END_TICKS + 80 {
		gtest_pump(sv, live, 1)
		if sv.round > round_before && sv.game.settings.mode == .Deathmatch do break
	}
	testing.expectf(t, sv.round > round_before, "the public deathmatch round ends and rotates")
	testing.expect_value(t, sv.game.settings.mode, game.Game_Mode.Deathmatch)

	rounds, _, rounds_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM deathmatch_rounds", nil)
	testing.expect(t, rounds_ok)
	testing.expect_value(t, rounds, i64(1))
	_, map_text, map_ok := gtest_scalar(&sv.gather.db, "SELECT map_name FROM deathmatch_rounds", nil)
	testing.expect(t, map_ok)
	testing.expect_value(t, map_text, "Arena")
	stats_rows, _, stats_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM deathmatch_stats", nil)
	testing.expect(t, stats_ok)
	testing.expect_value(t, stats_rows, i64(2))
	guest_rows, _, guest_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM deathmatch_stats WHERE account_id = 0", nil)
	testing.expect(t, guest_ok)
	testing.expect_value(t, guest_rows, i64(0))
	weapon_kills, _, weapon_ok := gtest_scalar(&sv.gather.db, "SELECT kills FROM deathmatch_weapon_stats WHERE account_id = ? AND weapon = 'AK-74'", {alice_id})
	testing.expect(t, weapon_ok)
	testing.expect_value(t, weapon_kills, i64(1))
	weapon_shots, _, weapon_shots_ok := gtest_scalar(&sv.gather.db, "SELECT shots_fired FROM deathmatch_weapon_stats WHERE account_id = ? AND weapon = 'AK-74'", {alice_id})
	testing.expect(t, weapon_shots_ok)
	testing.expect_value(t, weapon_shots, i64(1))
	dm_rating, _, rating_ok := gtest_scalar(&sv.gather.db, "SELECT mmr FROM deathmatch_ratings WHERE account_id = ?", {alice_id})
	testing.expect(t, rating_ok)
	testing.expect(t, dm_rating != 0, "the registered winner gets a deathmatch rating row")
}

// A deathmatch server with no rotation falls back to only the five deathmatch maps, and
// a CTF map given as its first map is refused.
@(test)
deathmatch_map_list_only_has_deathmatch_maps :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()
	config: res.Server_Config
	config = res.DEFAULT_SERVER_CONFIG
	config.server.port = 40065
	config.server.hostname = "DM map test"
	config.server.rcon = false
	config.lobby.public = false
	sv := new(Server)
	ok := server_init(sv, Options{
		config = &config, data_dir = game.DATA_DIR, first_map = "ctf_Ash",
		weapons = res.GATHER_WEAPONS, deathmatch = true,
	})
	testing.expect(t, ok)
	if !ok do return
	defer free(sv)
	defer server_destroy(sv)
	testing.expect_value(t, len(sv.maps), GATHER_DM_POOL_MAX)
	for name in sv.maps {
		in_pool := false
		for dm in GATHER_DM_MAP_POOL do in_pool ||= name == dm
		testing.expectf(t, in_pool, "deathmatch rotation has a non-deathmatch map %s", name)
		testing.expect(t, name != "ctf_Ash", "ctf_Ash is not a deathmatch map")
	}
	testing.expect(t, utils.short_string_text(&sv.map_name) != "ctf_Ash", "a CTF first map is refused by a deathmatch server")
}
