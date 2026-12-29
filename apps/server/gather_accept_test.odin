package server

import "core:os"
import "core:testing"
import "core:time"

import game "../../core/game"
import net "../../core/network"
import res "../../core/resources"

// The accept window on a standalone gather server (no lobby): the six queued players
// must all accept before the match starts, teams stay hidden while they decide, DECLINE
// leaves the queue, and letting the window run out removes the players who didn't accept
// and puts them on the cooldown.
//
//   odin test apps/server -define:ODIN_TEST_THREADS=1

GATHER_ACCEPT_TEST_PORT :: 40056
GATHER_ACCEPT_TEST_TIMEOUT_PORT :: 40057

@(test)
gather_standalone_accept_and_decline :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_standalone_accept_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	names := [6]string{"A1", "A2", "A3", "A4", "A5", "A6"}
	tokens := [6]string{"sa1", "sa2", "sa3", "sa4", "sa5", "sa6"}
	for i in 0 ..< 6 {
		testing.expectf(t, gtest_seed_account(&db, names[i], tokens[i], i32(1000 + i * 10), now) != 0, "seed %s", names[i])
	}
	gather_db_close(&db)

	config: res.Server_Config
	sv := gtest_start_gather(t, &config, GATHER_ACCEPT_TEST_PORT, db_path)
	defer free(sv)
	defer server_destroy(sv)

	clients: [6]^GTest_Client
	for i in 0 ..< 6 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], GATHER_ACCEPT_TEST_PORT), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([dynamic]^GTest_Client)
	defer delete(live)
	for c in clients do append(&live, c)
	testing.expect(t, gtest_clients_ready(sv, live[:], true), "all six connected")

	// Six queue on a standalone server: the accept window opens, with no match yet and no
	// team or roster shown while the six decide.
	for c in live do gtest_action(c, .Join_Queue, 0)
	for _ in 0 ..< 120 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.phase == .Accept do break
	}
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Accept)
	testing.expect(t, !sv.gather.active, "a standalone gather does not start before acceptance")
	testing.expect_value(t, sv.gather.roster_count, 0)
	gtest_pump(sv, live[:], 8)
	for c in live {
		testing.expectf(t, c.state.phase == .Accept && c.state.queued, "%s sees the accept window", c.name)
		testing.expectf(t, c.state.my_team == .None && c.state.roster_count == 0, "%s is shown no team during accept", c.name)
	}
	testing.expect_value(t, live[0].state.accept_count, u8(0))
	testing.expect_value(t, live[0].state.queue_count, u8(6))

	// Five accept: still waiting for the sixth.
	for i in 0 ..< 5 do gtest_action(live[i], .Accept_Gather, 0)
	gtest_pump(sv, live[:], 10)
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Accept)
	testing.expect(t, !sv.gather.active, "five accepts do not start the gather")
	testing.expect_value(t, live[0].state.accept_count, u8(5))
	testing.expect(t, live[0].state.accept_ready, "an accepting player sees their accepted mark")

	// The sixth declines: the queue reopens with the other five still queued.
	flint := live[5]
	flint_slot := flint.slot
	gtest_action(flint, .Decline_Gather, 0)
	for _ in 0 ..< 60 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.phase == .Idle do break
	}
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Idle)
	testing.expect(t, !sv.gather.active, "a decline does not start the gather")
	testing.expect_value(t, sv.gather.queue_count, 5)
	testing.expect(t, !sv.players[flint_slot].gather_queued, "the declining player left the queue")
	testing.expect_value(t, sv.gather.accept_deadline, u32(0))
	testing.expect_value(t, sv.gather.accept_done[flint_slot], false)

	// Queueing again opens the window again; now all six accept and the gather starts.
	gtest_action(flint, .Join_Queue, 0)
	for _ in 0 ..< 120 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.phase == .Accept do break
	}
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Accept)
	gtest_accept_six(t, sv, live[:])
	for _ in 0 ..< 120 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.active && sv.gather.phase == .Vote do break
	}
	testing.expect(t, sv.gather.active && sv.gather.phase == .Vote, "all six accepting starts the gather")
	testing.expect_value(t, sv.gather.roster_count, 6)
}

@(test)
gather_standalone_accept_timeout :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_standalone_accept_timeout_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	names := [6]string{"T1", "T2", "T3", "T4", "T5", "T6"}
	tokens := [6]string{"st1", "st2", "st3", "st4", "st5", "st6"}
	for i in 0 ..< 6 {
		testing.expectf(t, gtest_seed_account(&db, names[i], tokens[i], 1000, now) != 0, "seed %s", names[i])
	}
	gather_db_close(&db)

	config: res.Server_Config
	sv := gtest_start_gather(t, &config, GATHER_ACCEPT_TEST_TIMEOUT_PORT, db_path)
	defer free(sv)
	defer server_destroy(sv)

	clients: [6]^GTest_Client
	for i in 0 ..< 6 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], GATHER_ACCEPT_TEST_TIMEOUT_PORT), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([]^GTest_Client, 6, context.temp_allocator)
	copy(live, clients[:])
	testing.expect(t, gtest_clients_ready(sv, live, true), "all six connected")

	for c in live do gtest_action(c, .Join_Queue, 0)
	for _ in 0 ..< 120 {
		gtest_pump(sv, live, 1)
		if sv.gather.phase == .Accept do break
	}
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Accept)

	// Five accept; Flint lets the window run out.
	for i in 0 ..< 5 do gtest_action(clients[i], .Accept_Gather, 0)
	flint := clients[5]
	flint_slot := flint.slot
	for _ in 0 ..< GATHER_ACCEPT_SECONDS * game.TICK_RATE + 60 {
		gtest_pump(sv, live, 1)
		if sv.gather.phase == .Idle do break
	}
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Idle)
	testing.expect(t, !sv.gather.active, "a timed-out accept window does not start the gather")
	testing.expect(t, !sv.players[flint_slot].gather_queued, "the player who didn't accept left the queue")
	testing.expect_value(t, sv.gather.queue_count, 5)
	for i in 0 ..< 5 do testing.expectf(t, sv.players[clients[i].slot].gather_queued, "%s stays queued", clients[i].name)
	testing.expectf(t, gather_accept_cooldown_left(sv, flint_slot) > 0, "the player who didn't accept is on cooldown")

	// Queueing again immediately is refused with the reason.
	gtest_action(flint, .Join_Queue, 0)
	gtest_pump(sv, live, 8)
	testing.expect(t, !sv.players[flint_slot].gather_queued, "the cooldown keeps the player out of the queue")
	testing.expect(t, gtest_chat_text_has(flint, "You didn't accept the last gather in time"), "the player is told why")
}
