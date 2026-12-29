package server

import "core:os"
import "core:testing"
import "core:time"

import "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"

// The waiting-room party tests: friend parties in the public queue (whole on one team, at
// most two), clan parties (3v3 against another clan), invites and validation, leaving and
// disconnecting, queue reset, and the public/clan queue mutual exclusion. Real sockets and a
// real SQLite gather database with the social tables, like gather_social_test.odin.
//
//   odin test apps/server -define:ODIN_TEST_THREADS=1

GATHER_TEST_PORT_13 :: 40045 // friend party + public fill
GATHER_TEST_PORT_14 :: 40046 // two friend parties split
GATHER_TEST_PORT_15 :: 40047 // clan party 3v3 vs another clan
GATHER_TEST_PORT_16 :: 40048 // clan waiting/leaving/mutual exclusion
GATHER_TEST_PORT_17 :: 40049 // friend party leave/disconnect rules
GATHER_TEST_PORT_18 :: 40068 // clan accept decline/timeout

// Pump until every client is welcomed, has its gather state and pool, and its party state.
gtest_party_clients_ready :: proc(sv: ^Server, live: []^GTest_Client) -> bool {
	for _ in 0 ..< 300 {
		ready := true
		for c in live do ready = ready && c.welcomed && c.has_state && c.has_pool && c.has_party
		if ready do return true
		gtest_pump(sv, live, 1)
	}
	return false
}

// Whether the client's latest party state names `slot` as a member.
gtest_party_has_member :: proc(c: ^GTest_Client, slot: game.Soldier_Id) -> bool {
	if !c.has_party do return false
	for i in 0 ..< int(c.party.member_count) {
		if c.party.members[i].slot == u8(slot) do return true
	}
	return false
}

// Whether the client's latest party state lists `slot` as an invite candidate.
gtest_party_candidate_has :: proc(c: ^GTest_Client, slot: game.Soldier_Id) -> bool {
	if !c.has_party do return false
	for i in 0 ..< int(c.party.candidate_count) {
		if c.party.candidates[i].slot == u8(slot) do return true
	}
	return false
}

// Start a party with `start` (Start_Friend_Party or Join_Clan_Queue for a clan party), then
// invite and accept each member in turn.
gtest_party_form :: proc(sv: ^Server, live: []^GTest_Client, leader: ^GTest_Client, members: []^GTest_Client, start: net.Gather_Action) {
	gtest_action(leader, start, 0)
	gtest_pump(sv, live, 6)
	for m in members {
		gtest_action(leader, .Party_Invite, 0, u8(m.slot))
		gtest_pump(sv, live, 6)
		gtest_action(m, .Party_Accept, 0, u8(leader.slot))
		gtest_pump(sv, live, 6)
	}
}

// A friend party of three in the public gather: invites (leader only, friends only, one
// pending per target, max 3, clear on full/decline), the leader queues the whole party, and
// three solos fill to six. The party is kept whole on one team (Alpha here), with the
// highest MMR on each team its captain; all parties and the queue are reset at the start.
@(test)
gather_friend_party_public :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_friend_party_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	names := [6]string{"Lead", "F1", "F2", "F3", "S1", "S2"}
	tokens := [6]string{"lp1", "fp1", "fp2", "fp3", "sp1", "sp2"}
	mmrs := [6]i32{1000, 1050, 1100, 1200, 1300, 1400}
	ids: [6]i64
	for i in 0 ..< 6 {
		ids[i] = gtest_seed_account(&db, names[i], tokens[i], mmrs[i], now)
		testing.expectf(t, ids[i] != 0, "seed %s", names[i])
	}
	// Lead is friends with F1, F2 and F3; the solos have nobody.
	for i in 1 ..< 4 {
		if !gtest_seed_friends(&db, ids[0], ids[i], now) do testing.expectf(t, false, "seed Lead and %s as friends", names[i])
	}
	gather_db_close(&db)

	config: res.Server_Config
	sv := gtest_start_gather(t, &config, GATHER_TEST_PORT_13, db_path)
	defer free(sv)
	defer server_destroy(sv)

	clients: [6]^GTest_Client
	for i in 0 ..< 6 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], GATHER_TEST_PORT_13), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([dynamic]^GTest_Client)
	defer delete(live)
	for c in clients do append(&live, c)
	testing.expect(t, gtest_party_clients_ready(sv, live[:]), "all six connected")
	lead, f1, f2, f3, s1, s2 := clients[0], clients[1], clients[2], clients[3], clients[4], clients[5]

	// Initially nobody is in a party; the has-a-friend flag drives can_friend_queue.
	for c in live {
		testing.expectf(t, c.has_party && c.party.kind == .None && c.party.leader_slot == u8(net.GATHER_PARTY_NONE), "%s starts with no party", c.name)
		testing.expect_value(t, c.party.member_count, u8(0))
		testing.expect_value(t, c.party.queued, false)
	}
	testing.expect(t, lead.state.can_friend_queue && f1.state.can_friend_queue, "friends have can_friend_queue")
	testing.expect(t, !s1.state.can_friend_queue && !s2.state.can_friend_queue, "the solos have no friends")
	testing.expect(t, !lead.state.can_clan_queue, "nobody is in a clan")

	// Lead starts a friend party of one; candidates are the online friends, not the solos.
	gtest_action(lead, .Start_Friend_Party, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, lead.party.kind, net.Gather_Party_Kind.Friends)
	testing.expect_value(t, lead.party.leader_slot, u8(lead.slot))
	testing.expect_value(t, lead.party.member_count, u8(1))
	testing.expect(t, gtest_party_has_member(lead, lead.slot), "the leader is a member")
	testing.expect_value(t, lead.party.members[0].leader, true)
	testing.expect_value(t, utils.short_string_text(&lead.party.members[0].name), "Lead")
	testing.expect_value(t, lead.party.queued, false)
	testing.expect_value(t, lead.party.candidate_count, u8(3))
	testing.expect(t, gtest_party_candidate_has(lead, f1.slot) && gtest_party_candidate_has(lead, f2.slot) && gtest_party_candidate_has(lead, f3.slot), "the online friends are candidates")
	testing.expect(t, !gtest_party_candidate_has(lead, s1.slot) && !gtest_party_candidate_has(lead, s2.slot), "solos aren't candidates")
	for c in ([3]^GTest_Client{f1, f2, f3}) {
		testing.expectf(t, c.party.kind == .None && c.party.invite_count == 0, "%s has no invite yet", c.name)
	}

	// Invite validation: self, a non-friend, an empty slot.
	gtest_action(lead, .Party_Invite, 0, u8(lead.slot))
	gtest_pump(sv, live[:], 6)
	testing.expect(t, gtest_chat_text_has(lead, "You can't invite yourself."), "a self invite is refused")
	testing.expect_value(t, lead.party.invite_count, u8(0))
	gtest_action(lead, .Party_Invite, 0, u8(s1.slot))
	gtest_pump(sv, live[:], 6)
	testing.expect(t, gtest_chat_text_has(lead, "S1 isn't on your friends list."), "a non-friend invite is refused")
	testing.expect_value(t, s1.party.invite_count, u8(0))
	testing.expect_value(t, lead.party.candidate_count, u8(3))
	gtest_action(lead, .Party_Invite, 0, 30)
	gtest_pump(sv, live[:], 6)
	testing.expect(t, gtest_chat_text_has(lead, "That player isn't online."), "an empty slot invite is refused")

	// Lead invites F1: F1 gets the pending invite and stops being a candidate.
	gtest_action(lead, .Party_Invite, 0, u8(f1.slot))
	gtest_pump(sv, live[:], 6)
	testing.expect_value(t, f1.party.invite_count, u8(1))
	testing.expect_value(t, f1.party.invites[0].leader_slot, u8(lead.slot))
	testing.expect_value(t, utils.short_string_text(&f1.party.invites[0].leader_name), "Lead")
	testing.expect_value(t, f1.party.invites[0].kind, net.Gather_Party_Kind.Friends)
	testing.expect_value(t, f1.party.invites[0].clan.length, u8(0))
	testing.expect_value(t, lead.party.candidate_count, u8(2))
	testing.expect(t, !gtest_party_candidate_has(lead, f1.slot) && gtest_party_candidate_has(lead, f2.slot), "F1 is no longer a candidate")
	// A second invite to F1 is refused; F2 and F3 may each have their own pending invite.
	gtest_action(lead, .Party_Invite, 0, u8(f1.slot))
	gtest_pump(sv, live[:], 6)
	testing.expect(t, gtest_chat_text_has(lead, "F1 already has a pending party invite."), "a second invite to the same target is refused")
	testing.expect_value(t, f1.party.invite_count, u8(1))
	gtest_action(lead, .Party_Invite, 0, u8(f2.slot))
	gtest_action(lead, .Party_Invite, 0, u8(f3.slot))
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, f2.party.invite_count, u8(1))
	testing.expect_value(t, f3.party.invite_count, u8(1))
	testing.expect_value(t, lead.party.candidate_count, u8(0))

	// Accept is validated by the leader slot named in target; a wrong target is refused.
	gtest_action(f1, .Party_Accept, 0, u8(s1.slot))
	gtest_pump(sv, live[:], 6)
	testing.expect(t, gtest_chat_text_has(f1, "That party invite is no longer valid."), "accept with a wrong target is refused")
	testing.expect_value(t, f1.party.invite_count, u8(1))
	testing.expect_value(t, lead.party.member_count, u8(1))

	// F1 accepts: the party is two; F1 isn't the leader and can't invite.
	gtest_action(f1, .Party_Accept, 0, u8(lead.slot))
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, f1.party.kind, net.Gather_Party_Kind.Friends)
	testing.expect_value(t, f1.party.leader_slot, u8(lead.slot))
	testing.expect_value(t, f1.party.member_count, u8(2))
	testing.expect(t, gtest_party_has_member(f1, lead.slot) && gtest_party_has_member(f1, f1.slot), "F1 sees both members")
	testing.expect_value(t, f1.party.invite_count, u8(0))
	testing.expect_value(t, lead.party.member_count, u8(2))
	testing.expect(t, gtest_party_has_member(lead, f1.slot), "Lead sees F1 joined")
	gtest_action(f1, .Party_Invite, 0, u8(f2.slot))
	gtest_pump(sv, live[:], 6)
	testing.expect(t, gtest_chat_text_has(f1, "Only the party leader can invite players."), "a non-leader can't invite")
	testing.expect_value(t, f2.party.invite_count, u8(1))

	// F2 declines: its invite clears and it becomes a candidate again.
	gtest_action(f2, .Party_Decline, 0, u8(lead.slot))
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, f2.party.invite_count, u8(0))
	testing.expect_value(t, lead.party.candidate_count, u8(1))
	testing.expect(t, gtest_party_candidate_has(lead, f2.slot), "F2 is a candidate again")

	// Re-inviting F2 and accepting fills the party to three, clearing F3's pending invite.
	gtest_action(lead, .Party_Invite, 0, u8(f2.slot))
	gtest_pump(sv, live[:], 6)
	gtest_action(f2, .Party_Accept, 0, u8(lead.slot))
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, lead.party.member_count, u8(3))
	testing.expect(t, gtest_party_has_member(lead, f1.slot) && gtest_party_has_member(lead, f2.slot), "the party is Lead, F1, F2")
	testing.expect_value(t, lead.party.candidate_count, u8(0))
	testing.expect_value(t, f3.party.invite_count, u8(0))
	gtest_action(lead, .Party_Invite, 0, u8(f3.slot))
	gtest_pump(sv, live[:], 6)
	testing.expect(t, gtest_chat_text_has(lead, "Your party is full."), "a full party refuses invites")
	testing.expect_value(t, f3.party.invite_count, u8(0))
	gtest_action(f3, .Party_Accept, 0, u8(lead.slot))
	gtest_pump(sv, live[:], 6)
	testing.expect(t, gtest_chat_text_has(f3, "You have no pending party invite."), "a cleared invite can't be accepted")
	testing.expect_value(t, f3.party.kind, net.Gather_Party_Kind.None)

	// Queueing: a member can't queue the party; the leader queues all three.
	gtest_action(f1, .Join_Queue, 0)
	gtest_pump(sv, live[:], 6)
	testing.expect(t, gtest_chat_text_has(f1, "Only the party leader can queue the party."), "a member can't queue the party")
	testing.expect_value(t, sv.gather.queue_count, 0)
	gtest_action(lead, .Join_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_count, 3)
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Open)
	testing.expect_value(t, utils.short_string_text(&lead.state.queue_host), "Lead")
	testing.expect(t, lead.state.queued && f1.state.queued && f2.state.queued, "the party is queued")
	testing.expect(t, lead.party.queued && !f3.party.queued, "the party state says queued")
	testing.expect(t, f3.state.queue_eligible && s1.state.queue_eligible && s2.state.queue_eligible, "the public queue takes the solos")
	testing.expect_value(t, f3.party.kind, net.Gather_Party_Kind.None)

	// Three solos fill the public queue: the accept window opens with the teams still
	// hidden; once all six accept, the gather starts with the party whole.
	gtest_action(f3, .Join_Queue, 0)
	gtest_action(s1, .Join_Queue, 0)
	gtest_action(s2, .Join_Queue, 0)
	gtest_accept_six(t, sv, live[:])
	for _ in 0 ..< 120 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.active do break
	}
	testing.expect(t, sv.gather.active, "the public queue starts a gather after all six accept")
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Vote)
	testing.expect_value(t, sv.gather.roster_count, 6)
	// The party (size 3) is Alpha; the three solos are Bravo.
	testing.expect_value(t, sv.gather.roster[0], lead.slot)
	testing.expect_value(t, sv.gather.roster[1], f1.slot)
	testing.expect_value(t, sv.gather.roster[2], f2.slot)
	testing.expect_value(t, sv.players[lead.slot].team, res.Team.Alpha)
	testing.expect_value(t, sv.players[f1.slot].team, res.Team.Alpha)
	testing.expect_value(t, sv.players[f2.slot].team, res.Team.Alpha)
	for c in ([3]^GTest_Client{f3, s1, s2}) {
		testing.expectf(t, sv.players[c.slot].team == res.Team.Bravo, "%s is on Bravo", c.name)
	}
	// Captains: the highest MMR on each team, F2 (1100) and S2 (1400).
	testing.expect_value(t, sv.players[f2.slot].gather_captain, true)
	testing.expect_value(t, sv.players[s2.slot].gather_captain, true)
	testing.expect_value(t, sv.players[lead.slot].gather_captain, false)
	testing.expect_value(t, sv.players[s1.slot].gather_captain, false)
	// The gather start dissolves all parties and resets the queue.
	gtest_pump(sv, live[:], 8)
	for c in live {
		testing.expectf(t, c.party.kind == .None && c.party.member_count == 0 && !c.party.queued, "%s's party is dissolved by the gather", c.name)
		testing.expectf(t, !c.state.queued, "%s isn't queued during the gather", c.name)
	}
	for &party in sv.gather.parties do testing.expect(t, !party.active, "no party survives the gather start")
	testing.expect_value(t, sv.gather.queue_count, 0)
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Open)
	testing.expect_value(t, utils.short_string_text(&lead.state.queue_host), "")
}

// Two friend parties of two in the public queue plus two solos: the split keeps both pairs
// whole, picks the minimal MMR difference and is deterministic; a third friend party is
// refused; every party (even one never queued) is dissolved when the gather starts.
@(test)
gather_two_friend_parties_split :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_two_parties_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	names := [8]string{"A1", "A2", "B1", "B2", "C1", "C2", "S1", "S2"}
	tokens := [8]string{"a1t", "a2t", "b1t", "b2t", "c1t", "c2t", "s1t", "s2t"}
	mmrs := [8]i32{1000, 1000, 1100, 1100, 1000, 1000, 1000, 1000}
	ids: [8]i64
	for i in 0 ..< 8 {
		ids[i] = gtest_seed_account(&db, names[i], tokens[i], mmrs[i], now)
		testing.expectf(t, ids[i] != 0, "seed %s", names[i])
	}
	if !gtest_seed_friends(&db, ids[0], ids[1], now) do testing.expect(t, false, "seed A friends")
	if !gtest_seed_friends(&db, ids[2], ids[3], now) do testing.expect(t, false, "seed B friends")
	if !gtest_seed_friends(&db, ids[4], ids[5], now) do testing.expect(t, false, "seed C friends")
	gather_db_close(&db)

	config: res.Server_Config
	sv := gtest_start_gather(t, &config, GATHER_TEST_PORT_14, db_path)
	defer free(sv)
	defer server_destroy(sv)

	clients: [8]^GTest_Client
	for i in 0 ..< 8 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], GATHER_TEST_PORT_14), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([dynamic]^GTest_Client)
	defer delete(live)
	for c in clients do append(&live, c)
	testing.expect(t, gtest_party_clients_ready(sv, live[:]), "all eight connected")
	a1, a2, b1, b2 := clients[0], clients[1], clients[2], clients[3]
	c1, c2, s1, s2 := clients[4], clients[5], clients[6], clients[7]

	// Three friend parties of two; C's stays unqueued.
	gtest_party_form(sv, live[:], a1, []^GTest_Client{a2}, .Start_Friend_Party)
	gtest_party_form(sv, live[:], b1, []^GTest_Client{b2}, .Start_Friend_Party)
	gtest_party_form(sv, live[:], c1, []^GTest_Client{c2}, .Start_Friend_Party)
	testing.expect_value(t, a1.party.member_count, u8(2))
	testing.expect_value(t, b1.party.member_count, u8(2))
	testing.expect_value(t, c1.party.member_count, u8(2))
	testing.expect(t, a1.party.kind == .Friends && b1.party.kind == .Friends && c1.party.kind == .Friends, "all three are friend parties")

	// A and B queue their pairs: four in the public queue, two friend parties.
	gtest_action(a1, .Join_Queue, 0)
	gtest_pump(sv, live[:], 8)
	gtest_action(b1, .Join_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_count, 4)
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Open)
	testing.expect_value(t, utils.short_string_text(&a1.state.queue_host), "A1")
	testing.expect(t, a1.party.queued && b1.party.queued && !c1.party.queued, "only A and B are queued")
	// A third friend party is refused: at most two may be in the public queue.
	testing.expect(t, !c1.state.queue_eligible, "a third friend party isn't eligible")
	gtest_action(c1, .Join_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect(t, gtest_chat_text_has(c1, "At most two friend parties can be in the public queue at once."), "a third friend party is refused")
	testing.expect_value(t, sv.gather.queue_count, 4)
	testing.expect_value(t, c1.party.queued, false)

	// Two solos fill the queue to six; all six accept.
	gtest_action(s1, .Join_Queue, 0)
	gtest_action(s2, .Join_Queue, 0)
	gtest_accept_six(t, sv, live[:])
	for _ in 0 ..< 120 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.active do break
	}
	testing.expect(t, sv.gather.active, "six accepting starts the gather")
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Vote)
	testing.expect_value(t, sv.gather.roster_count, 6)

	// Each pair is whole; the two pairs are on opposite teams; one solo fills each team.
	testing.expect_value(t, sv.players[a1.slot].team, sv.players[a2.slot].team)
	testing.expect_value(t, sv.players[b1.slot].team, sv.players[b2.slot].team)
	testing.expect(t, sv.players[a1.slot].team != sv.players[b1.slot].team, "the two friend parties are on opposite teams")
	testing.expect(t, sv.players[s1.slot].team != sv.players[s2.slot].team, "one solo fills each team")
	// The best whole-party split: (1000+1000+1000) vs (1100+1100+1000), difference 200.
	alpha_sum, bravo_sum: i32
	for s in sv.gather.roster {
		if sv.players[s].team == .Alpha {
			alpha_sum += sv.players[s].mmr
		} else if sv.players[s].team == .Bravo {
			bravo_sum += sv.players[s].mmr
		}
	}
	diff := alpha_sum - bravo_sum
	if diff < 0 do diff = -diff
	testing.expect_value(t, diff, i32(200))
	// Lowest valid mask and the highest MMR in each team: A1 (tie with its pair, queue
	// order) and B1 (1100) are the captains.
	testing.expect(t, sv.players[a1.slot].team == .Alpha, "the lowest valid mask keeps A on Alpha")
	testing.expect_value(t, sv.players[a1.slot].gather_captain, true)
	testing.expect_value(t, sv.players[b1.slot].gather_captain, true)
	testing.expect_value(t, sv.players[a2.slot].gather_captain, false)
	testing.expect_value(t, sv.players[b2.slot].gather_captain, false)

	// Every party, including the unqueued C, is dissolved at the start; queue is reset.
	gtest_pump(sv, live[:], 8)
	for c in live do testing.expectf(t, c.party.kind == .None && c.party.member_count == 0, "%s's party is dissolved", c.name)
	for &party in sv.gather.parties do testing.expect(t, !party.active, "no party survives the gather start")
	testing.expect_value(t, sv.gather.queue_count, 0)
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Open)
}

// Clan parties: a full clan party waits in the clan queue; the same clan can't wait twice;
// a full party from another clan challenges at once and starts a 3v3 with the waiting
// party as Alpha and the challenger Bravo (no MMR balancing; captains highest MMR per clan).
@(test)
gather_clan_party_match :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_clan_party_match_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	names := [9]string{"R1", "R2", "R3", "R4", "R5", "R6", "B1", "B2", "B3"}
	tokens := [9]string{"r1t", "r2t", "r3t", "r4t", "r5t", "r6t", "b1t", "b2t", "b3t"}
	mmrs := [9]i32{1000, 1200, 1100, 1000, 1000, 1000, 1300, 1200, 1400}
	ids: [9]i64
	for i in 0 ..< 9 {
		ids[i] = gtest_seed_account(&db, names[i], tokens[i], mmrs[i], now)
		testing.expectf(t, ids[i] != 0, "seed %s", names[i])
	}
	if _, ok := gtest_seed_clan(&db, "Red", "RED", ids[0], ids[:6], now); !ok {
		testing.expect(t, false, "seed Red clan")
	}
	if _, ok := gtest_seed_clan(&db, "Blue", "BLU", ids[6], ids[6:9], now); !ok {
		testing.expect(t, false, "seed Blue clan")
	}
	gather_db_close(&db)

	config: res.Server_Config
	sv := gtest_start_gather(t, &config, GATHER_TEST_PORT_15, db_path)
	defer free(sv)
	defer server_destroy(sv)

	clients: [9]^GTest_Client
	for i in 0 ..< 9 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], GATHER_TEST_PORT_15), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([dynamic]^GTest_Client)
	defer delete(live)
	for c in clients do append(&live, c)
	testing.expect(t, gtest_party_clients_ready(sv, live[:]), "all nine connected")
	r1, r2, r3 := clients[0], clients[1], clients[2]
	r4, r5, r6 := clients[3], clients[4], clients[5]
	b1, b2, b3 := clients[6], clients[7], clients[8]

	// .Join_Clan_Queue with no party starts Red's first clan party; clanmates are the
	// candidates and another clan can't be invited.
	gtest_action(r1, .Join_Clan_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, r1.party.kind, net.Gather_Party_Kind.Clan)
	testing.expect_value(t, r1.party.leader_slot, u8(r1.slot))
	testing.expect_value(t, r1.party.member_count, u8(1))
	testing.expect_value(t, utils.short_string_text(&r1.party.members[0].name), "RED R1")
	testing.expect_value(t, r1.party.candidate_count, u8(5))
	testing.expect(t, gtest_party_candidate_has(r1, r2.slot) && gtest_party_candidate_has(r1, r6.slot), "clanmates are candidates")
	testing.expect(t, !gtest_party_candidate_has(r1, b1.slot), "another clan isn't a candidate")
	gtest_action(r1, .Party_Invite, 0, u8(b1.slot))
	gtest_pump(sv, live[:], 6)
	testing.expect(t, gtest_chat_text_has(r1, "B1 isn't in your clan."), "a non-clan invite is refused")
	testing.expect_value(t, b1.party.invite_count, u8(0))
	gtest_action(r1, .Party_Invite, 0, u8(r2.slot))
	gtest_pump(sv, live[:], 6)
	gtest_action(r2, .Party_Accept, 0, u8(r1.slot))
	gtest_pump(sv, live[:], 6)
	gtest_action(r1, .Party_Invite, 0, u8(r3.slot))
	gtest_pump(sv, live[:], 6)
	gtest_action(r3, .Party_Accept, 0, u8(r1.slot))
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, r1.party.member_count, u8(3))
	testing.expect(t, r1.party.kind == .Clan && r2.party.kind == .Clan && r3.party.kind == .Clan, "the party is a clan party")

	// The full Red party enters the clan queue and waits for another clan.
	testing.expect(t, r1.state.queue_eligible, "a full clan party may enter the clan queue")
	gtest_action(r1, .Join_Clan_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Clan)
	testing.expect_value(t, sv.gather.queue_count, 3)
	testing.expect_value(t, utils.short_string_text(&r1.state.queue_host), "RED R1")
	testing.expect_value(t, utils.short_string_text(&r1.state.queue_clan), "Red")
	testing.expect(t, r1.state.queued && r2.state.queued && r3.state.queued, "the waiting party is queued")
	testing.expect_value(t, r1.party.queued, true)
	for c in live {
		testing.expectf(t, c.party.clan_waiting && utils.short_string_text(&c.party.waiting_clan) == "Red" && c.party.waiting_size == u8(3), "%s sees Red waiting", c.name)
	}

	// A second Red party forms while Red waits; entering the clan queue is refused: the
	// same clan can't wait twice.
	gtest_party_form(sv, live[:], r4, []^GTest_Client{r5, r6}, .Join_Clan_Queue)
	testing.expect_value(t, r4.party.member_count, u8(3))
	testing.expect_value(t, r4.party.queued, false)
	testing.expect(t, !r4.state.queue_eligible, "a second party from the waiting clan isn't eligible")
	gtest_action(r4, .Join_Clan_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect(t, gtest_chat_text_has(r4, "A clan party from Red is already waiting. Challenge another clan."), "the same clan's second party is refused")
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Clan)
	testing.expect_value(t, sv.gather.queue_count, 3)
	testing.expect_value(t, utils.short_string_text(&r1.state.queue_host), "RED R1")
	testing.expect_value(t, r4.party.queued, false)

	// Blue's full party is formed while Red waits (forming alongside a wait is fine), then
	// challenges: the accept window opens with the teams still hidden, and once all six
	// accept the gather starts with Red as Alpha and Blue as Bravo.
	gtest_party_form(sv, live[:], b1, []^GTest_Client{b2, b3}, .Join_Clan_Queue)
	testing.expect_value(t, b1.party.member_count, u8(3))
	testing.expect_value(t, b1.party.queued, false)
	testing.expect(t, b1.state.queue_eligible, "a full party from another clan may challenge")
	testing.expect(t, !r4.state.queue_eligible, "the waiting clan's other party still can't enter")
	gtest_action(b1, .Join_Clan_Queue, 0)
	for _ in 0 ..< 120 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.phase == .Accept do break
	}
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Accept)
	testing.expect(t, !sv.gather.active, "the clan challenge waits for all six to accept")
	gtest_pump(sv, live[:], 6)
	// No teams are shown during the accept window: the state has no roster or team, and the
	// six names are sorted rather than listed as Red (Alpha) then Blue (Bravo).
	testing.expect_value(t, sv.gather.roster_count, 0)
	for c in ([6]^GTest_Client{r1, r2, r3, b1, b2, b3}) {
		testing.expectf(t, c.state.my_team == .None && c.state.roster_count == 0, "%s sees no team during accept", c.name)
	}
	testing.expect_value(t, utils.short_string_text(&r1.state.queue_names[0]), "BLU B1")
	testing.expect_value(t, utils.short_string_text(&r1.state.queue_names[5]), "RED R3")
	for c in ([6]^GTest_Client{r1, r2, r3, b1, b2, b3}) {
		testing.expectf(t, c.state.queued && !c.state.accept_ready, "%s is queued for the accept window", c.name)
	}
	testing.expect(t, r1.state.queue_kind == .Clan && r1.state.queue_count == 6, "both clan parties are in the accept window")

	gtest_accept_six(t, sv, live[:])
	for _ in 0 ..< 120 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.active && sv.gather.phase == .Vote do break
	}
	testing.expect(t, sv.gather.active, "all six accepting starts the clan gather")
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Vote)
	testing.expect_value(t, sv.gather.roster_count, 6)
	// Red (the waiting party) is Alpha in its party order; Blue (challenger) is Bravo.
	expected_roster := [6]game.Soldier_Id{r1.slot, r2.slot, r3.slot, b1.slot, b2.slot, b3.slot}
	testing.expect_value(t, sv.gather.roster, expected_roster)
	for c in ([3]^GTest_Client{r1, r2, r3}) do testing.expectf(t, sv.players[c.slot].team == res.Team.Alpha, "%s is Alpha", c.name)
	for c in ([3]^GTest_Client{b1, b2, b3}) do testing.expectf(t, sv.players[c.slot].team == res.Team.Bravo, "%s is Bravo", c.name)
	// Captains: highest MMR per clan, R2 (1200) and B3 (1400).
	testing.expect_value(t, sv.players[r2.slot].gather_captain, true)
	testing.expect_value(t, sv.players[b3.slot].gather_captain, true)
	testing.expect_value(t, sv.players[r1.slot].gather_captain, false)
	testing.expect_value(t, sv.players[r3.slot].gather_captain, false)
	testing.expect_value(t, sv.players[b1.slot].gather_captain, false)
	testing.expect_value(t, sv.players[b2.slot].gather_captain, false)
	// The match start resets the queue and dissolves every party (including Red's second).
	gtest_pump(sv, live[:], 8)
	for c in live do testing.expectf(t, c.party.kind == .None && c.party.member_count == 0 && !c.party.queued, "%s's party is dissolved", c.name)
	for &party in sv.gather.parties do testing.expect(t, !party.active, "no party survives the gather start")
	for i in 0 ..< MAX_PLAYERS do testing.expect(t, sv.gather.party_of[i] == nil, "no player stays in a party")
	testing.expect_value(t, sv.gather.queue_count, 0)
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Open)
	testing.expect_value(t, sv.gather.queue_clan.length, u8(0))
}

// Clan accept: a challenge opens the accept window; a decline unqueues the declining
// party and leaves the other clan waiting; when the window times out, the party with a
// player who didn't accept is unqueued (that player on cooldown) and the fully accepting
// party stays waiting with the right clan metadata.
@(test)
gather_clan_accept_decline_and_timeout :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_clan_accept_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	names := [6]string{"R1", "R2", "R3", "B1", "B2", "B3"}
	tokens := [6]string{"ca1", "ca2", "ca3", "cb1", "cb2", "cb3"}
	mmrs := [6]i32{1000, 1100, 1200, 1000, 1100, 1200}
	ids: [6]i64
	for i in 0 ..< 6 {
		ids[i] = gtest_seed_account(&db, names[i], tokens[i], mmrs[i], now)
		testing.expectf(t, ids[i] != 0, "seed %s", names[i])
	}
	if _, ok := gtest_seed_clan(&db, "Red", "RED", ids[0], ids[:3], now); !ok {
		testing.expect(t, false, "seed Red clan")
	}
	if _, ok := gtest_seed_clan(&db, "Blue", "BLU", ids[3], ids[3:6], now); !ok {
		testing.expect(t, false, "seed Blue clan")
	}
	gather_db_close(&db)

	config: res.Server_Config
	sv := gtest_start_gather(t, &config, GATHER_TEST_PORT_18, db_path)
	defer free(sv)
	defer server_destroy(sv)

	clients: [6]^GTest_Client
	for i in 0 ..< 6 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], GATHER_TEST_PORT_18), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([dynamic]^GTest_Client)
	defer delete(live)
	for c in clients do append(&live, c)
	testing.expect(t, gtest_party_clients_ready(sv, live[:]), "all six connected")
	r1, r2, r3, b1, b2, b3 := clients[0], clients[1], clients[2], clients[3], clients[4], clients[5]

	// Red waits; Blue challenges, opening the accept window.
	gtest_party_form(sv, live[:], r1, []^GTest_Client{r2, r3}, .Join_Clan_Queue)
	gtest_action(r1, .Join_Clan_Queue, 0)
	gtest_pump(sv, live[:], 8)
	gtest_party_form(sv, live[:], b1, []^GTest_Client{b2, b3}, .Join_Clan_Queue)
	gtest_action(b1, .Join_Clan_Queue, 0)
	for _ in 0 ..< 120 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.phase == .Accept do break
	}
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Accept)
	testing.expect(t, !sv.gather.active, "the clan challenge waits for acceptance")
	testing.expect_value(t, sv.gather.queue_count, 6)

	// Blue's B2 declines: Blue is unqueued, Red stays waiting as the clan queue's only party.
	gtest_action(b2, .Decline_Gather, 0)
	for _ in 0 ..< 60 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.phase == .Idle do break
	}
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Idle)
	testing.expect(t, !sv.gather.active, "a clan decline does not start the gather")
	testing.expect_value(t, sv.gather.queue_count, 3)
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Clan)
	testing.expect_value(t, utils.short_string_text(&r1.state.queue_clan), "Red")
	testing.expect(t, r1.state.queued && r2.state.queued && r3.state.queued, "Red stays queued for another opponent")
	testing.expect(t, r1.party.queued && !b1.party.queued, "Red's party stays queued and Blue's is only formed")
	testing.expect(t, b1.party.kind == .Clan && b1.party.member_count == 3, "Blue's party is still formed")
	testing.expect(t, !b1.state.queued && !b2.state.queued && !b3.state.queued, "Blue left the clan queue")

	// Blue re-enters; Red and two of Blue accept, but B3 lets the window run out.
	gtest_action(b1, .Join_Clan_Queue, 0)
	for _ in 0 ..< 120 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.phase == .Accept do break
	}
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Accept)
	for c in ([5]^GTest_Client{r1, r2, r3, b1, b2}) do gtest_action(c, .Accept_Gather, 0)
	gtest_pump(sv, live[:], 10)
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Accept)
	b3_slot := b3.slot
	for _ in 0 ..< GATHER_ACCEPT_SECONDS * game.TICK_RATE + 60 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.phase == .Idle do break
	}
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Idle)
	testing.expect(t, !sv.gather.active, "a clan timeout does not start the gather")
	testing.expect_value(t, sv.gather.queue_count, 3)
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Clan)
	testing.expect_value(t, utils.short_string_text(&r1.state.queue_clan), "Red")
	testing.expect(t, r1.state.queued && r2.state.queued && r3.state.queued, "the fully accepting party stays waiting")
	testing.expect(t, r1.party.queued && !b1.party.queued, "Red stays queued and Blue is unqueued after the timeout")
	testing.expect(t, !b1.state.queued && !b2.state.queued && !b3.state.queued, "Blue left the clan queue on the timeout")
	testing.expectf(t, gather_accept_cooldown_left(sv, b3_slot) > 0, "the player who didn't accept is on cooldown")
	testing.expectf(t, gather_accept_cooldown_left(sv, b1.slot) == 0, "a player who did accept is not on cooldown")
}

// Clan waiting and leaving: the leader's .Leave_Queue clears the wait keeping the party;
// a member's .Party_Leave cancels the wait and the party can re-invite and retry; a leader
// leaving (here .Party_Leave, then a disconnect) disbands and unqueues everyone; public and
// clan queues can't coexist; forming parties alongside either is allowed.
@(test)
gather_clan_party_waiting :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_clan_waiting_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	names := [6]string{"R1", "R2", "R3", "R4", "Nope", "Pub"}
	tokens := [6]string{"cr1", "cr2", "cr3", "cr4", "cn1", "cp1"}
	ids: [6]i64
	for i in 0 ..< 6 {
		ids[i] = gtest_seed_account(&db, names[i], tokens[i], 1000, now)
		testing.expectf(t, ids[i] != 0, "seed %s", names[i])
	}
	if _, ok := gtest_seed_clan(&db, "Red", "RED", ids[0], ids[:4], now); !ok {
		testing.expect(t, false, "seed Red clan")
	}
	gather_db_close(&db)

	config: res.Server_Config
	sv := gtest_start_gather(t, &config, GATHER_TEST_PORT_16, db_path)
	defer free(sv)
	defer server_destroy(sv)

	clients: [6]^GTest_Client
	for i in 0 ..< 6 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], GATHER_TEST_PORT_16), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([dynamic]^GTest_Client)
	defer delete(live)
	for c in clients do append(&live, c)
	testing.expect(t, gtest_party_clients_ready(sv, live[:]), "all six connected")
	r1, r2, r3, r4, nope, pub := clients[0], clients[1], clients[2], clients[3], clients[4], clients[5]

	// A player with no clan can't start a clan party.
	gtest_action(nope, .Join_Clan_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect(t, gtest_chat_text_has(nope, "You need to be in a clan to start a clan party."), "a clanless player is refused")
	testing.expect_value(t, nope.party.kind, net.Gather_Party_Kind.None)
	testing.expect(t, !nope.state.can_clan_queue, "and has no can_clan_queue")

	// Red's party of three waits in the clan queue.
	gtest_party_form(sv, live[:], r1, []^GTest_Client{r2, r3}, .Join_Clan_Queue)
	gtest_action(r1, .Join_Clan_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Clan)
	testing.expect_value(t, sv.gather.queue_count, 3)
	testing.expect_value(t, utils.short_string_text(&r1.state.queue_clan), "Red")
	testing.expect(t, r1.state.queued && r2.state.queued && r3.state.queued, "the clan party is waiting")

	// While a clan party waits, the public queue is closed: a solo and a clanless solo are
	// refused, but forming a party alongside the wait is fine.
	gtest_action(pub, .Join_Queue, 0)
	gtest_pump(sv, live[:], 6)
	testing.expect(t, gtest_chat_text_has(pub, "A clan party is waiting for an opponent."), "the public queue is closed while a clan party waits")
	testing.expect_value(t, pub.state.queued, false)
	gtest_action(r4, .Join_Queue, 0)
	gtest_pump(sv, live[:], 6)
	testing.expect(t, gtest_chat_text_has(r4, "A clan party is waiting for an opponent."), "a clan member's solo public join is refused too")
	testing.expect_value(t, r4.state.queued, false)
	gtest_action(r4, .Join_Clan_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, r4.party.kind, net.Gather_Party_Kind.Clan)
	testing.expect_value(t, r4.party.member_count, u8(1))
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Clan)
	gtest_action(r4, .Party_Leave, 0) // leader of its own one-man party: disbands it
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, r4.party.kind, net.Gather_Party_Kind.None)
	testing.expect_value(t, sv.gather.queue_count, 3)

	// The waiting leader's .Leave_Queue clears the clan wait but keeps the party formed.
	gtest_action(r1, .Leave_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_count, 0)
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Open)
	testing.expect(t, !r1.state.queued && !r2.state.queued && !r3.state.queued, "the party unqueued")
	testing.expect(t, r1.party.kind == .Clan && r1.party.member_count == 3 && !r1.party.queued, "the clan party stays formed, unqueued")
	testing.expect(t, !r1.party.clan_waiting && r1.party.waiting_clan.length == 0, "no clan wait remains")

	// A public queue with players blocks entering the clan queue.
	gtest_action(pub, .Join_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_count, 1)
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Open)
	testing.expect(t, pub.state.queued, "the solo is in the public queue")
	testing.expect(t, !r1.state.queue_eligible, "the clan party can't enter while the public queue has players")
	gtest_action(r1, .Join_Clan_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect(t, gtest_chat_text_has(r1, "The public queue has players waiting"), "clan entry is refused while the public queue has players")
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Open)
	testing.expect_value(t, sv.gather.queue_count, 1)
	testing.expect_value(t, r1.party.queued, false)
	gtest_action(pub, .Leave_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_count, 0)

	// Re-enter the wait; a member's .Party_Leave cancels the wait and the party stays formed
	// with two, able to invite again.
	gtest_action(r1, .Join_Clan_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Clan)
	testing.expect_value(t, sv.gather.queue_count, 3)
	gtest_action(r3, .Party_Leave, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_count, 0)
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Open)
	testing.expect(t, !r1.state.queued && !r2.state.queued, "the wait was cancelled")
	testing.expect(t, r1.party.kind == .Clan && r1.party.member_count == 2 && !r1.party.queued, "the party stays formed with two")
	testing.expect_value(t, r3.party.kind, net.Gather_Party_Kind.None)
	testing.expect(t, !r3.state.queued, "the leaver isn't queued")
	gtest_action(r1, .Party_Invite, 0, u8(r3.slot))
	gtest_pump(sv, live[:], 6)
	testing.expect_value(t, r3.party.invite_count, u8(1))
	gtest_action(r3, .Party_Accept, 0, u8(r1.slot))
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, r1.party.member_count, u8(3))
	gtest_action(r1, .Join_Clan_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Clan)
	testing.expect_value(t, sv.gather.queue_count, 3)

	// The leader's .Party_Leave disbands the party and unqueues everyone.
	gtest_action(r1, .Party_Leave, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_count, 0)
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Open)
	testing.expect(t, !r2.state.queued && !r3.state.queued, "the members were unqueued")
	testing.expect(t, r2.party.kind == .None && r3.party.kind == .None && r1.party.kind == .None, "the party is disbanded")
	for i in 0 ..< MAX_PLAYERS do testing.expect(t, sv.gather.party_of[i] == nil, "nobody is in a party")

	// A leader disconnecting while waiting also disbands the party and cancels the wait.
	gtest_party_form(sv, live[:], r2, []^GTest_Client{r3, r4}, .Join_Clan_Queue)
	gtest_action(r2, .Join_Clan_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Clan)
	testing.expect_value(t, sv.gather.queue_count, 3)
	net.net_close(&r2.link)
	for _ in 0 ..< 120 {
		gtest_pump(sv, live[:], 1)
		if !sv.players[r2.slot].joined && sv.gather.queue_count == 0 do break
	}
	testing.expect(t, !sv.players[r2.slot].joined, "the leader left the server")
	testing.expect_value(t, sv.gather.queue_count, 0)
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Open)
	testing.expect(t, !r3.state.queued && !r4.state.queued, "the party was unqueued")
	testing.expect(t, r3.party.kind == .None && r4.party.kind == .None, "the party was disbanded")
	for i in 0 ..< MAX_PLAYERS do testing.expect(t, sv.gather.party_of[i] == nil, "nobody is in a party after the leader left")
}

// Friend party leave/queue rules: a member can't unqueue alone (the leader's .Leave_Queue
// unqueues the party but keeps it formed); a member's .Party_Leave removes them and their
// public queue entry while the rest stays queued; the leader's .Party_Leave or a leader
// disconnect disbands and unqueues everyone; the queue resets to open when empty.
@(test)
gather_friend_party_leave_rules :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_party_leave_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	names := [4]string{"Lead", "A", "B", "Solo"}
	tokens := [4]string{"pl1", "pa1", "pb1", "ps1"}
	ids: [4]i64
	for i in 0 ..< 4 {
		ids[i] = gtest_seed_account(&db, names[i], tokens[i], 1000, now)
		testing.expectf(t, ids[i] != 0, "seed %s", names[i])
	}
	// Lead-A, Lead-B and A-B are friends (A and B need their own friendship for the last case).
	if !gtest_seed_friends(&db, ids[0], ids[1], now) do testing.expect(t, false, "seed Lead and A as friends")
	if !gtest_seed_friends(&db, ids[0], ids[2], now) do testing.expect(t, false, "seed Lead and B as friends")
	if !gtest_seed_friends(&db, ids[1], ids[2], now) do testing.expect(t, false, "seed A and B as friends")
	gather_db_close(&db)

	config: res.Server_Config
	sv := gtest_start_gather(t, &config, GATHER_TEST_PORT_17, db_path)
	defer free(sv)
	defer server_destroy(sv)

	clients: [4]^GTest_Client
	for i in 0 ..< 4 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], GATHER_TEST_PORT_17), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([dynamic]^GTest_Client)
	defer delete(live)
	for c in clients do append(&live, c)
	testing.expect(t, gtest_party_clients_ready(sv, live[:]), "all four connected")
	lead, a, b := clients[0], clients[1], clients[2]

	gtest_party_form(sv, live[:], lead, []^GTest_Client{a, b}, .Start_Friend_Party)
	testing.expect_value(t, lead.party.member_count, u8(3))

	// Queued party: a member can't leave the queue alone; the leader's .Leave_Queue unqueues
	// the party but keeps it formed.
	gtest_action(lead, .Join_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_count, 3)
	gtest_action(a, .Leave_Queue, 0)
	gtest_pump(sv, live[:], 6)
	testing.expect(t, gtest_chat_text_has(a, "Only the party leader can leave the queue."), "a member can't unqueue the party alone")
	testing.expect_value(t, sv.gather.queue_count, 3)
	testing.expect(t, a.state.queued, "A is still queued")
	gtest_action(lead, .Leave_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_count, 0)
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Open)
	testing.expect(t, !lead.state.queued && !a.state.queued && !b.state.queued, "the party unqueued")
	testing.expect(t, lead.party.kind == .Friends && lead.party.member_count == 3 && !lead.party.queued, "the party stays formed")

	// Re-queue; B (a member) .Party_Leave removes B and B's queue entry; the rest stays queued.
	gtest_action(lead, .Join_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_count, 3)
	gtest_action(b, .Party_Leave, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect(t, b.party.kind == .None && !b.state.queued, "B left the party and the queue")
	testing.expect_value(t, lead.party.member_count, u8(2))
	testing.expect(t, lead.party.queued && a.state.queued, "the rest of the party stays queued")
	testing.expect_value(t, sv.gather.queue_count, 2)
	testing.expect_value(t, utils.short_string_text(&lead.state.queue_host), "Lead")

	// B joins solo: L, A (party) and B (solo) are queued, three in all.
	gtest_action(b, .Join_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_count, 3)
	testing.expect(t, b.state.queued && b.party.kind == .None, "B is queued solo")
	testing.expect_value(t, utils.short_string_text(&lead.state.queue_host), "Lead")

	// A (member) .Party_Leave removes A and A's queue entry; the leader alone stays queued.
	gtest_action(a, .Party_Leave, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect(t, a.party.kind == .None && !a.state.queued, "A left the party and the queue")
	testing.expect(t, lead.party.kind == .Friends && lead.party.member_count == 1 && lead.party.queued, "Lead's one-man party stays queued")
	testing.expect_value(t, sv.gather.queue_count, 2)

	// The leader's .Leave_Queue now unqueues only its one-man party; B's solo entry stays.
	gtest_action(lead, .Leave_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_count, 1)
	testing.expect(t, !lead.state.queued && b.state.queued, "Lead unqueued; B is still queued")
	testing.expect(t, lead.party.kind == .Friends && lead.party.member_count == 1 && !lead.party.queued, "Lead's party stays formed")
	testing.expect_value(t, utils.short_string_text(&b.state.queue_host), "B")
	// The leader's .Party_Leave disbands the one-man party; B's queue entry is untouched.
	gtest_action(lead, .Party_Leave, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect(t, lead.party.kind == .None && b.state.queued, "the leader's party disbanded; B still queued")
	testing.expect_value(t, sv.gather.queue_count, 1)
	gtest_action(b, .Leave_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_count, 0)
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Open)
	testing.expect(t, !b.state.queued, "B unqueued")

	// A leader disconnecting while its party is queued disbands the party and unqueues the
	// other member; the queue resets to open.
	gtest_action(a, .Start_Friend_Party, 0)
	gtest_pump(sv, live[:], 6)
	gtest_action(a, .Party_Invite, 0, u8(b.slot))
	gtest_pump(sv, live[:], 6)
	gtest_action(b, .Party_Accept, 0, u8(a.slot))
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, a.party.member_count, u8(2))
	gtest_action(a, .Join_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_count, 2)
	net.net_close(&a.link)
	for _ in 0 ..< 120 {
		gtest_pump(sv, live[:], 1)
		if !sv.players[a.slot].joined && sv.gather.queue_count == 0 do break
	}
	testing.expect(t, !sv.players[a.slot].joined, "the leader left the server")
	testing.expect_value(t, sv.gather.queue_count, 0)
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Open)
	testing.expect(t, b.party.kind == .None && !b.state.queued, "B was unqueued and the party disbanded")
	for i in 0 ..< MAX_PLAYERS do testing.expect(t, sv.gather.party_of[i] == nil, "nobody is in a party after the leader left")
}
