package server

import "core:os"
import "core:testing"
import "core:time"

import net "../../core/network"
import res "../../core/resources"

// A standalone Mach gather server: this tree's client signs in with its extended Mach
// Hello, receives the gather state and map pool through extension packets, and joins
// the public queue with a Mach extension action.
GATHER_MACH_TEST_PORT :: 40050

@(test)
gather_mach_queue :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_gather_mach_test")
	if !db_ok do return
	defer os.remove_all(dir)
	defer gather_db_close(&db)
	now := i64(time.to_unix_seconds(time.now()))
	account := gtest_seed_account(&db, "MachPlayer", "machtoken", 1000, now)
	testing.expect(t, account != 0, "seeded the account")

	config: res.Server_Config
	sv := gtest_start_gather(t, &config, GATHER_MACH_TEST_PORT, db_path, .Mach)
	defer server_destroy(sv)
	testing.expect(t, sv.options.protocol == .Mach)
	testing.expect(t, !sv.game.settings.rope && !sv.game.settings.downroll, "Mach leaves rope and glide roll off")
	testing.expect(t, .Shuriken in sv.game.settings.guns_off && .Lightsaber in sv.game.settings.guns_off, "and the current-only guns")

	c := new(GTest_Client)
	defer free(c)
	testing.expect(t, gtest_open(c, "MachPlayer", "machtoken", GATHER_MACH_TEST_PORT, .Mach))
	clients := [1]^GTest_Client{c}
	joined := false
	for _ in 0 ..< 120 {
		gtest_pump(sv, clients[:], 1)
		if c.welcomed && c.has_state && c.has_pool {
			joined = true
			break
		}
	}
	testing.expect(t, joined, "the Mach client joined, and got the gather state and map pool as extensions")
	testing.expect(t, c.state.phase == .Idle && !c.state.queued, "idle and not queued")
	testing.expect(t, c.pool.count == net.GATHER_POOL_MAX, "the fifteen-map pool came")

	gtest_action(c, .Join_Queue, 0)
	queued := false
	for _ in 0 ..< 80 {
		gtest_pump(sv, clients[:], 1)
		if c.state.queued && c.state.queue_count == 1 {
			queued = true
			break
		}
	}
	testing.expect(t, queued, "the Mach Gather_Action joined the public queue")
	testing.expect(t, c.state.queue_eligible, "and the state says so")

	gtest_action(c, .Leave_Queue, 0)
	left := false
	for _ in 0 ..< 80 {
		gtest_pump(sv, clients[:], 1)
		if !c.state.queued && c.state.queue_count == 0 {
			left = true
			break
		}
	}
	testing.expect(t, left, "and leaving emptied it")
}
