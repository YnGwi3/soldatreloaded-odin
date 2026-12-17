package server

import sa "core:container/small_array"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

import "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"

// The social batch's server tests: assists and the series MVP, per-player pause (!p / !up),
// friend/clan chat and the clan/friend gather queues. Real sockets and a real SQLite
// gather database with the platform's social tables, like gather_test.odin.
//
//   odin test apps/server -define:ODIN_TEST_THREADS=1

GATHER_TEST_PORT_4 :: 40036 // non-gather refusal
GATHER_TEST_PORT_5 :: 40037 // social chat
GATHER_TEST_PORT_6 :: 40038 // clan queue
GATHER_TEST_PORT_7 :: 40039 // friend queue
GATHER_TEST_PORT_8 :: 40040 // pause in the waiting-room deathmatch
GATHER_TEST_PORT_9 :: 40041 // pause in a gather map
GATHER_TEST_PORT_10 :: 40042 // faction chat
GATHER_TEST_PORT_11 :: 40043 // direct messages
GATHER_TEST_PORT_12 :: 40044 // social poll: menu-origin rows and the startup cursor

// A fresh temporary directory with an opened gather database.
gtest_temp_db :: proc(t: ^testing.T, dir_name: string) -> (dir, db_path: string, db: Gather_DB, ok: bool) {
	temp, temp_err := os.temp_directory(context.temp_allocator)
	testing.expectf(t, temp_err == nil, "temp directory: %v", temp_err)
	dir = utils.temp_path(temp, dir_name)
	os.remove_all(dir)
	os.make_directory_all(dir)
	db_path = utils.temp_path(dir, "gather.db")
	db, ok = gather_db_open(db_path)
	testing.expectf(t, ok, "open the gather database %s", db_path)
	return
}

// A gather server on `port` over `db_path`; `config` must outlive it.
gtest_start_gather :: proc(t: ^testing.T, config: ^res.Server_Config, port: u16, db_path: string) -> (sv: ^Server) {
	config^ = res.DEFAULT_SERVER_CONFIG
	config.server.port = port
	config.server.hostname = "Gather social test"
	config.server.rcon = false
	config.lobby.public = false
	sv = new(Server)
	ok := server_init(sv, Options{
		config = config, data_dir = game.DATA_DIR, first_map = "ctf_Guardian",
		weapons = res.GATHER_WEAPONS, gather = true, gather_db = db_path,
	})
	testing.expectf(t, ok, "the gather server starts on port %d", port)
	return
}

// One directed friends row.
gtest_seed_friend_row :: proc(db: ^Gather_DB, a, b, now: i64) -> bool {
	stmt, prepared := gdb_prepare(db.conn, `INSERT OR IGNORE INTO friends (account_id, friend_account_id, created_at) VALUES (?, ?, ?)`)
	if !prepared || stmt == nil do return false
	ok := gdb_bind_i64(stmt, 1, a) && gdb_bind_i64(stmt, 2, b) && gdb_bind_i64(stmt, 3, now)
	if ok do _, ok = gdb_step(stmt)
	gdb_finalize(stmt)
	return ok
}

// A friendship as the platform stores it: both directions.
gtest_seed_friends :: proc(db: ^Gather_DB, a, b, now: i64) -> bool {
	return gtest_seed_friend_row(db, a, b, now) && gtest_seed_friend_row(db, b, a, now)
}

// A clan and its members; `owner` is the owner role, the rest are members.
gtest_seed_clan :: proc(db: ^Gather_DB, name, tag: string, owner: i64, members: []i64, now: i64) -> (clan_id: i64, ok: bool) {
	stmt, prepared := gdb_prepare(db.conn, `INSERT INTO clans (name, tag, owner_account_id, faction, created_at) VALUES (?, ?, ?, '', ?)`)
	if !prepared || stmt == nil do return
	good := gdb_bind_text(stmt, 1, name) && gdb_bind_text(stmt, 2, tag) && gdb_bind_i64(stmt, 3, owner) && gdb_bind_i64(stmt, 4, now)
	if good do _, good = gdb_step(stmt)
	gdb_finalize(stmt)
	if !good do return
	clan_id = gdb_last_id(db.conn)
	for member in members {
		role := "owner" if member == owner else "member"
		mstmt, mprepared := gdb_prepare(db.conn, `INSERT INTO clan_members (clan_id, account_id, role, joined_at) VALUES (?, ?, ?, ?)`)
		if !mprepared || mstmt == nil do return clan_id, false
		mgood := gdb_bind_i64(mstmt, 1, clan_id) && gdb_bind_i64(mstmt, 2, member) && gdb_bind_text(mstmt, 3, role) && gdb_bind_i64(mstmt, 4, now)
		if mgood do _, mgood = gdb_step(mstmt)
		gdb_finalize(mstmt)
		if !mgood do return clan_id, false
	}
	return clan_id, true
}

// Pump until every client is welcomed, has its gather state (and, if asked, the pool).
gtest_clients_ready :: proc(sv: ^Server, live: []^GTest_Client, with_pool := false) -> bool {
	for _ in 0 ..< 240 {
		ready := true
		for c in live do ready = ready && c.welcomed && c.has_state && (!with_pool || c.has_pool)
		if ready do return true
		gtest_pump(sv, live, 1)
	}
	return false
}

// Pump until every client is welcomed (for a server with no gather state).
gtest_clients_welcomed :: proc(sv: ^Server, live: []^GTest_Client) -> bool {
	for _ in 0 ..< 240 {
		ready := true
		for c in live do ready = ready && c.welcomed
		if ready do return true
		gtest_pump(sv, live, 1)
	}
	return false
}

// Whether `c` heard any chat line containing `needle`.
gtest_chat_text_has :: proc(c: ^GTest_Client, needle: string) -> bool {
	for &m in sa.slice(&c.chat_lines) {
		if strings.contains(utils.short_string_text(&m.text), needle) do return true
	}
	return false
}

// How many chat lines containing `needle` `c` heard; `player_only` leaves out the server's
// own lines, so an echo (a player line) and a refusal (a server line) can be told apart.
gtest_chat_count :: proc(c: ^GTest_Client, needle: string, player_only: bool) -> int {
	n := 0
	for &m in sa.slice(&c.chat_lines) {
		if player_only && m.slot == nil do continue
		if strings.contains(utils.short_string_text(&m.text), needle) do n += 1
	}
	return n
}

// The first chat line `c` heard containing `needle`.
gtest_find_chat :: proc(c: ^GTest_Client, needle: string) -> (m: net.Msg_Chat, found: bool) {
	for &line in sa.slice(&c.chat_lines) {
		if strings.contains(utils.short_string_text(&line.text), needle) do return line, true
	}
	return {}, false
}

// A player's chosen faction on the platform profile (account_profiles).
gtest_seed_faction :: proc(db: ^Gather_DB, account_id: i64, faction: string, now: i64) -> bool {
	stmt, prepared := gdb_prepare(db.conn, `
		INSERT OR REPLACE INTO account_profiles (account_id, faction, updated_at)
		VALUES (?, ?, ?)`)
	if !prepared || stmt == nil do return false
	ok := gdb_bind_i64(stmt, 1, account_id) && gdb_bind_text(stmt, 2, faction) && gdb_bind_i64(stmt, 3, now)
	if ok do _, ok = gdb_step(stmt)
	gdb_finalize(stmt)
	return ok
}

// A social_messages row as the platform's POST /api/social/chat writes it; returns its id
// (0 on failure). `clan_id` and `target_id` are 0 for NULL.
gtest_seed_social_message :: proc(db: ^Gather_DB, channel, faction: string, clan_id, sender_id, target_id: i64, text: string, now: i64) -> i64 {
	stmt, prepared := gdb_prepare(db.conn, `
		INSERT INTO social_messages (channel, faction, clan_id, sender_account_id, target_account_id, text, created_at)
		VALUES (?, ?, ?, ?, ?, ?, ?)`)
	if !prepared || stmt == nil do return 0
	ok := gdb_bind_text(stmt, 1, channel) && gdb_bind_text(stmt, 2, faction)
	if ok {
		if clan_id != 0 {
			ok = gdb_bind_i64(stmt, 3, clan_id)
		} else {
			ok = gdb_bind_null(stmt, 3)
		}
	}
	if ok do ok = gdb_bind_i64(stmt, 4, sender_id)
	if ok {
		if target_id != 0 {
			ok = gdb_bind_i64(stmt, 5, target_id)
		} else {
			ok = gdb_bind_null(stmt, 5)
		}
	}
	if ok do ok = gdb_bind_text(stmt, 6, text) && gdb_bind_i64(stmt, 7, now)
	if ok do _, ok = gdb_step(stmt)
	gdb_finalize(stmt)
	if !ok do return 0
	return gdb_last_id(db.conn)
}

// Count the social_messages rows matching `filter` (a test-controlled SQL fragment).
gtest_social_count :: proc(db: ^Gather_DB, filter: string) -> i64 {
	n, _, ok := gtest_scalar(db, fmt.tprintf("SELECT COUNT(*) FROM social_messages WHERE %s", filter), nil)
	return n if ok else -1
}

// Social tests send several commands in a burst; the separate chat-flood kick (tested in
// tests/server) counts every line, so keep the sender's warnings well below its threshold.
gtest_no_chat_flood :: proc(sv: ^Server, slot: game.Soldier_Id) {
	if int(slot) < MAX_PLAYERS do sv.players[slot].chat_warnings = -1000
}

// ---------------------------------------------------------------------------------
// Assists and the MVP

// The assist rules without sockets: most recent teammate of the killer, five seconds, one
// per kill, cleared on death, and none from self-damage, friendly fire, bots or suicides.
@(test)
gather_assists_rules :: proc(t: ^testing.T) {
	sv := new(Server)
	defer free(sv)
	sv.gather.enabled = true
	sv.gather.active = true
	sv.gather.phase = .Playing
	sv.game = new(game.Game)
	defer free(sv.game)
	// 0, 1, 2 are Alpha; 3, 4, 5 are Bravo; 6 is a joined spectator; 7 is a bot (not joined).
	teams := [6]res.Team{.Alpha, .Alpha, .Alpha, .Bravo, .Bravo, .Bravo}
	for i in 0 ..< 6 {
		sv.players[i].joined = true
		sv.players[i].gather_in_match = true
		sv.players[i].team = teams[i]
	}
	sv.players[6].joined = true
	sv.players[6].team = .Spectator

	step_damage :: proc(sv: ^Server, tick: u32, attacker, target: game.Soldier_Id, amount: f32) {
		sv.ticks = tick
		sa.clear(&sv.game.output.events)
		sa.clear(&sv.game.output.rulings)
		sa.push_back(&sv.game.output.rulings, game.Damage{attacker = attacker, target = target, weapon = .AK74, amount = amount, part = 1, health_before = 100})
		gather_observe_tick(sv)
	}
	step_kill :: proc(sv: ^Server, tick: u32, killer, target: game.Soldier_Id) {
		sv.ticks = tick
		sa.clear(&sv.game.output.events)
		sa.clear(&sv.game.output.rulings)
		sa.push_back(&sv.game.output.rulings, game.Kill{killer = killer, target = target, weapon = .AK74, part = 0})
		gather_observe_tick(sv)
	}

	// 0 and 1 (both Alpha, the killer's team) hit Bravo 3, 1 most recently; 2 (Alpha) kills 3.
	// The most recent teammate of the killer gets the one assist.
	step_damage(sv, 100, 0, 3, 20)
	step_damage(sv, 101, 1, 3, 30)
	step_kill(sv, 102, 2, 3)
	testing.expect_value(t, sv.gather.stats[1].assists, i64(1))
	testing.expect_value(t, sv.gather.stats[0].assists, i64(0))
	testing.expect_value(t, sv.gather.stats[2].assists, i64(0))
	testing.expect_value(t, sv.gather.stats[2].kills, i64(1))
	testing.expect_value(t, sv.gather.stats[3].deaths, i64(1))

	// One assist per kill and the victim's damage record cleared on death: a second kill of
	// 3 inside the five seconds credits nobody, even though 1's hit was still fresh.
	step_kill(sv, 110, 0, 3)
	testing.expect_value(t, sv.gather.stats[1].assists, i64(1))

	// Two teammates hit the same victim in the same tick: the later ruling is the most
	// recent, not the lower slot. 0 hits 3, then 2 hits 3, then 1 kills 3: 2 gets the assist.
	step_damage(sv, 120, 0, 3, 10)
	step_damage(sv, 120, 2, 3, 10)
	step_kill(sv, 120, 1, 3)
	testing.expect_value(t, sv.gather.stats[2].assists, i64(1))
	testing.expect_value(t, sv.gather.stats[0].assists, i64(0))
	testing.expect_value(t, sv.gather.stats[1].assists, i64(1))

	// Five seconds: exactly five counts, one tick past doesn't.
	step_damage(sv, 200, 1, 4, 15)
	step_kill(sv, 200 + u32(GATHER_ASSIST_TICKS), 0, 4)
	testing.expect_value(t, sv.gather.stats[1].assists, i64(2))
	step_damage(sv, 300, 1, 5, 15)
	step_kill(sv, 300 + u32(GATHER_ASSIST_TICKS) + 1, 0, 5)
	testing.expect_value(t, sv.gather.stats[1].assists, i64(2))

	// A suicide never credits an assist and clears the victim's record: 1 hits 3, 3 kills
	// himself, then 0 kills 3; 1's fresh hit doesn't carry over to the second death.
	step_damage(sv, 400, 1, 3, 15)
	step_kill(sv, 401, 3, 3)
	testing.expect_value(t, sv.gather.stats[1].assists, i64(2))
	step_kill(sv, 402, 0, 3)
	testing.expect_value(t, sv.gather.stats[1].assists, i64(2))

	// Friendly fire (the victim's own teammate 4) is not an assist for the enemy killer.
	step_damage(sv, 500, 4, 5, 20)
	step_kill(sv, 501, 0, 5)
	testing.expect_value(t, sv.gather.stats[4].assists, i64(0))
	testing.expect_value(t, sv.gather.stats[1].assists, i64(2))

	// Self-damage creates no record; a bot's (7) hit creates none and a bot's kill credits
	// nobody, even with a teammate's fresh hit on the victim.
	step_damage(sv, 600, 7, 4, 20)
	step_kill(sv, 601, 0, 4)
	testing.expect_value(t, sv.gather.stats[1].assists, i64(2))
	step_damage(sv, 610, 1, 5, 20)
	step_kill(sv, 611, 7, 5)
	testing.expect_value(t, sv.gather.stats[1].assists, i64(2))
	step_damage(sv, 700, 3, 3, 30)
	step_kill(sv, 701, 0, 3)
	testing.expect_value(t, sv.gather.stats[3].assists, i64(0))
	testing.expect_value(t, sv.gather.stats[1].assists, i64(2))
}

// The MVP formula and its tie-break order, over the series stat lines.
@(test)
gather_mvp_rules :: proc(t: ^testing.T) {
	g: Gather
	reset :: proc(g: ^Gather) {
		g.roster_count = 6
		for i in 0 ..< 6 {
			g.roster[i] = game.Soldier_Id(i)
			g.series_accounts[i] = i64(i + 1)
		}
		for i in 0 ..< MAX_PLAYERS do g.series_stats[i] = {}
	}
	reset(&g)

	// No roster: no MVP.
	empty: Gather
	testing.expect_value(t, gather_mvp_slot(&empty), u8(net.GATHER_MVP_NONE))
	// Six players with no recorded stats: also no MVP.
	testing.expect_value(t, gather_mvp_slot(&g), u8(net.GATHER_MVP_NONE))

	// Score: captures and returns beat a kill only when they add up higher; here slot 4's
	// capture (300) beats slot 1's one kill (100).
	g.series_stats[1] = {kills = 1}
	g.series_stats[4] = {captures = 1}
	testing.expect_value(t, gather_mvp_slot(&g), u8(4))

	// Tie-break: more kills. Slot 5 has 1 kill (100); slot 2 has 100 damage, T=1 so the
	// ratio term is capped at 3 (25*3 = 75) and 0.25*100 = 25: both score 100.
	reset(&g)
	g.series_stats[2] = {damage_dealt = 100, damage_taken = 1}
	g.series_stats[5] = {kills = 1, damage_taken = 1}
	testing.expect_value(t, gather_mvp_slot(&g), u8(5))

	// Tie-break: more assists. Slot 5 has a kill and an assist (160); slot 2 has a kill and
	// a flag return (100 + 60 = 160); kills tie, so the assist wins.
	reset(&g)
	g.series_stats[5] = {kills = 1, assists = 1}
	g.series_stats[2] = {kills = 1, returns = 1}
	testing.expect_value(t, gather_mvp_slot(&g), u8(5))

	// Tie-break: more captures. Slot 5 has a capture (300); slot 2 has five flag returns
	// (300); kills and assists tie, so the capture wins.
	reset(&g)
	g.series_stats[5] = {captures = 1}
	g.series_stats[2] = {returns = 5}
	testing.expect_value(t, gather_mvp_slot(&g), u8(5))

	// Tie-break: more damage dealt. Slot 5 has 100 damage with T=1 (25 + 75 = 100); slot 1
	// has a grab and a return (40 + 60 = 100); kills, assists and captures tie, so damage
	// wins.
	reset(&g)
	g.series_stats[5] = {damage_dealt = 100, damage_taken = 1}
	g.series_stats[1] = {grabs = 1, returns = 1}
	testing.expect_value(t, gather_mvp_slot(&g), u8(5))

	// Tie-break: fewer deaths. Slot 5 has a kill and a return with two deaths (160 - 60 =
	// 100); slot 2 has a kill alone (100); the rest ties, so fewer deaths wins.
	reset(&g)
	g.series_stats[5] = {kills = 1, returns = 1, deaths = 2}
	g.series_stats[2] = {kills = 1}
	testing.expect_value(t, gather_mvp_slot(&g), u8(2))

	// Tie-break: lower slot. Slots 4 and 1 have identical stats; 1 wins.
	reset(&g)
	g.series_stats[4] = {kills = 2, deaths = 1}
	g.series_stats[1] = {kills = 2, deaths = 1}
	testing.expect_value(t, gather_mvp_slot(&g), u8(1))
}

// ---------------------------------------------------------------------------------
// Social chat

// Off the gather server (a guest on a public one), every social chat command is refused
// clearly; /dm and /deathmatch stay the waiting-room deathmatch toggle.
@(test)
social_chat_requires_gather :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	config: res.Server_Config = res.DEFAULT_SERVER_CONFIG
	config.server.port = GATHER_TEST_PORT_4
	config.server.hostname = "Public test"
	config.server.rcon = false
	config.lobby.public = false
	sv := new(Server)
	defer free(sv)
	testing.expect(t, server_init(sv, Options{config = &config, data_dir = game.DATA_DIR, first_map = "ctf_Ash"}))
	defer server_destroy(sv)

	guest := new(GTest_Client)
	defer free(guest)
	testing.expect(t, gtest_open(guest, "Guest", "", GATHER_TEST_PORT_4))
	defer if guest.link.host != nil do net.net_close(&guest.link)
	live := []^GTest_Client{guest}
	testing.expect(t, gtest_clients_welcomed(sv, live), "the guest joined the public server")
	gtest_no_chat_flood(sv, guest.slot)
	gtest_say(guest, "/f hello")
	gtest_say(guest, "/c hello")
	gtest_say(guest, "/faction hello")
	gtest_say(guest, "/fa hello")
	gtest_say(guest, "/w Bob hello")
	gtest_say(guest, "/pm Bob hello")
	gtest_say(guest, "/msg Bob hello")
	gtest_say(guest, "/dm Bob hello")
	gtest_pump(sv, live, 10)
	testing.expect(t, gtest_chat_text_has(guest, "Friends chat is only available on the gather server."), "friends chat is refused off the gather server")
	testing.expect(t, gtest_chat_text_has(guest, "Clan chat is only available on the gather server."), "clan chat is refused off the gather server")
	testing.expect(t, gtest_chat_text_has(guest, "Faction chat is only available on the gather server."), "faction chat is refused off the gather server")
	testing.expect(t, gtest_chat_text_has(guest, "Direct messages are only available on the gather server."), "direct messages are refused off the gather server")
	testing.expect(t, gtest_chat_text_has(guest, "Deathmatch is the gather server's waiting room."), "/dm stays the deathmatch toggle")
	testing.expect_value(t, gtest_chat_count(guest, "hello", true), 0)
}

// /f is the direct friend broadcast; /c is stored as a clan social_messages row and let
// the poll deliver it to online clan members and the sender's echo. Only the right accounts
// see either, player-coloured and prefixed; everyone else sees nothing.
@(test)
gather_social_chat :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_social_chat_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	names := [4]string{"Alice", "Bobby", "Cara", "Dan"}
	tokens := [4]string{"sa1", "sb2", "sc3", "sd4"}
	ids: [4]i64
	for i in 0 ..< 4 {
		ids[i] = gtest_seed_account(&db, names[i], tokens[i], 1000, now)
		testing.expectf(t, ids[i] != 0, "seed %s", names[i])
	}
	// Alice and Bobby share a clan; Alice and Cara are friends; Dan has neither.
	clan_id, clan_ok := gtest_seed_clan(&db, "Comrades", "CMD", ids[0], []i64{ids[0], ids[1]}, now)
	if !clan_ok {
		testing.expect(t, false, "seed the clan")
	}
	testing.expect(t, gtest_seed_friends(&db, ids[0], ids[2], now), "seed Alice and Cara as friends")
	gather_db_close(&db)

	config: res.Server_Config
	sv := gtest_start_gather(t, &config, GATHER_TEST_PORT_5, db_path)
	defer free(sv)
	defer server_destroy(sv)

	clients: [4]^GTest_Client
	for i in 0 ..< 4 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], GATHER_TEST_PORT_5), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([dynamic]^GTest_Client)
	defer delete(live)
	for c in clients do append(&live, c)
	testing.expect(t, gtest_clients_ready(sv, live[:], true), "all four connected")
	alice, bobby, cara, dan := clients[0], clients[1], clients[2], clients[3]
	for c in live do gtest_no_chat_flood(sv, c.slot)

	// /f: Alice's only friend is Cara. Bobby is only a clanmate, Dan neither.
	gtest_say(alice, "/f hello friends")
	gtest_pump(sv, live[:], 10)
	testing.expect_value(t, gtest_chat_count(alice, "hello friends", true), 1)
	testing.expect_value(t, gtest_chat_count(cara, "hello friends", true), 1)
	testing.expect_value(t, gtest_chat_count(bobby, "hello friends", false), 0)
	testing.expect_value(t, gtest_chat_count(dan, "hello friends", false), 0)
	for &m in sa.slice(&cara.chat_lines) {
		if !strings.contains(utils.short_string_text(&m.text), "hello friends") do continue
		if slot, has := m.slot.?; has do testing.expect_value(t, slot, alice.slot)
		testing.expect(t, strings.has_prefix(utils.short_string_text(&m.text), "[friends] "), "the friends line is prefixed")
	}
	// Friend chat is direct and not stored in the platform's social_messages.
	testing.expect_value(t, gtest_social_count(&sv.gather.db, "1 = 1"), i64(0))

	// /c: stored as a clan row; the poll delivers it to Alice and Bobby, and the sender's
	// echo is player-coloured with the [clan] prefix; Cara and Dan don't see it.
	gtest_say(alice, "/c clan talk")
	gtest_pump(sv, live[:], 10)
	testing.expect_value(t, gtest_chat_count(alice, "clan talk", true), 1)
	testing.expect_value(t, gtest_chat_count(bobby, "clan talk", true), 1)
	testing.expect_value(t, gtest_chat_count(cara, "clan talk", false), 0)
	testing.expect_value(t, gtest_chat_count(dan, "clan talk", false), 0)
	if m, found := gtest_find_chat(bobby, "clan talk"); found {
		testing.expect(t, strings.has_prefix(utils.short_string_text(&m.text), "[clan] "), "the clan line is prefixed")
		if slot, has := m.slot.?; has do testing.expect_value(t, slot, alice.slot)
	} else {
		testing.expect(t, false, "Bobby heard the clan line")
	}
	testing.expect_value(t, gtest_social_count(&sv.gather.db, "channel = 'clan'"), i64(1))
	_, clan_row_text, clan_text_ok := gtest_scalar(&sv.gather.db, "SELECT text FROM social_messages WHERE channel = 'clan' ORDER BY id DESC LIMIT 1", nil)
	testing.expect(t, clan_text_ok)
	testing.expect_value(t, clan_row_text, "clan talk")
	clan_row_clan, _, clan_row_clan_ok := gtest_scalar(&sv.gather.db, "SELECT clan_id FROM social_messages WHERE channel = 'clan' ORDER BY id DESC LIMIT 1", nil)
	testing.expect(t, clan_row_clan_ok)
	testing.expect_value(t, clan_row_clan, clan_id)
	clan_row_sender, _, clan_row_sender_ok := gtest_scalar(&sv.gather.db, "SELECT sender_account_id FROM social_messages WHERE channel = 'clan' ORDER BY id DESC LIMIT 1", nil)
	testing.expect(t, clan_row_sender_ok)
	testing.expect_value(t, clan_row_sender, ids[0])

	// The long forms work, and the first word is case-insensitive.
	gtest_say(alice, "/Friends alias friends")
	gtest_pump(sv, live[:], 10)
	testing.expect_value(t, gtest_chat_count(cara, "alias friends", true), 1)
	gtest_say(bobby, "/Clan alias clan")
	gtest_pump(sv, live[:], 10)
	testing.expect_value(t, gtest_chat_count(alice, "alias clan", true), 1)
	testing.expect_value(t, gtest_chat_count(dan, "alias clan", false), 0)
	testing.expect_value(t, gtest_social_count(&sv.gather.db, "channel = 'clan'"), i64(2))

	// Dan has no friends and no clan: he is told, and only his own echo (friends) is seen.
	gtest_say(dan, "/f secret friendless")
	gtest_say(dan, "/c secret clanless")
	gtest_pump(sv, live[:], 10)
	testing.expect_value(t, gtest_chat_count(dan, "secret friendless", true), 1)
	testing.expect_value(t, gtest_chat_count(dan, "secret clanless", false), 0)
	testing.expect(t, gtest_chat_text_has(dan, "None of your friends are online."), "a player with no friends online is told")
	testing.expect(t, gtest_chat_text_has(dan, "You are not in a clan."), "a player with no clan is told")
	testing.expect_value(t, gtest_chat_count(alice, "secret friendless", false), 0)
	testing.expect_value(t, gtest_chat_count(cara, "secret friendless", false), 0)
	// Neither Dan's friend line nor his refused clan line is stored.
	testing.expect_value(t, gtest_social_count(&sv.gather.db, "channel = 'clan'"), i64(2))
	testing.expect_value(t, gtest_social_count(&sv.gather.db, "1 = 1"), i64(2))

	// With the friend offline, the sender still gets an echo and is told nobody is online.
	net.net_close(&cara.link)
	gtest_pump(sv, live[:], 12)
	gtest_say(alice, "/f offline note")
	gtest_pump(sv, live[:], 10)
	testing.expect_value(t, gtest_chat_count(alice, "offline note", true), 1)
	testing.expect(t, gtest_chat_text_has(alice, "None of your friends are online."), "an offline friend list is told")
	testing.expect_value(t, gtest_chat_count(bobby, "offline note", false), 0)

	// With the clanmate offline too, the sender is told no clan member is online.
	net.net_close(&bobby.link)
	gtest_pump(sv, live[:], 12)
	gtest_say(alice, "/c offline clan")
	gtest_pump(sv, live[:], 10)
	testing.expect_value(t, gtest_chat_count(alice, "offline clan", true), 1)
	testing.expect(t, gtest_chat_text_has(alice, "No other clan members are online."), "an empty clan chat is told")
	testing.expect_value(t, gtest_chat_count(dan, "offline clan", false), 0)
	// The offline clanmate's copy stays in social_messages for the Social page.
	testing.expect_value(t, gtest_social_count(&sv.gather.db, "channel = 'clan'"), i64(3))
}

// /faction and /fa: stored as a faction social_messages row and delivered by the poll to
// the online players of the sender's chosen faction (echo included), not to other factions
// or players without one. A player without a faction, an empty message, and menu-origin
// rows (online and offline sender) are covered too.
@(test)
gather_social_faction_chat :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_faction_chat_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	// Alice, Cara and the offline Eve are Communists; Bobby is a Fascist; Dan has none.
	names := [5]string{"Alice", "Bobby", "Cara", "Dan", "Eve"}
	tokens := [5]string{"fa1", "fb2", "fc3", "fd4", "fe5"}
	ids: [5]i64
	for i in 0 ..< 5 {
		ids[i] = gtest_seed_account(&db, names[i], tokens[i], 1000, now)
		testing.expectf(t, ids[i] != 0, "seed %s", names[i])
	}
	testing.expect(t, gtest_seed_faction(&db, ids[0], "communists", now), "Alice's faction")
	testing.expect(t, gtest_seed_faction(&db, ids[1], "fascists", now), "Bobby's faction")
	testing.expect(t, gtest_seed_faction(&db, ids[2], "communists", now), "Cara's faction")
	testing.expect(t, gtest_seed_faction(&db, ids[4], "communists", now), "Eve's faction")
	gather_db_close(&db)

	config: res.Server_Config
	sv := gtest_start_gather(t, &config, GATHER_TEST_PORT_10, db_path)
	defer free(sv)
	defer server_destroy(sv)

	clients: [4]^GTest_Client
	for i in 0 ..< 4 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], GATHER_TEST_PORT_10), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([dynamic]^GTest_Client)
	defer delete(live)
	for c in clients do append(&live, c)
	testing.expect(t, gtest_clients_ready(sv, live[:], true), "all four connected")
	alice, bobby, cara, dan := clients[0], clients[1], clients[2], clients[3]
	for c in live do gtest_no_chat_flood(sv, c.slot)

	// /faction: Alice's Communists reach Alice (echo) and Cara, not Bobby (Fascist) or Dan.
	gtest_say(alice, "/faction hello commies")
	gtest_pump(sv, live[:], 10)
	testing.expect_value(t, gtest_chat_count(alice, "hello commies", true), 1)
	testing.expect_value(t, gtest_chat_count(cara, "hello commies", true), 1)
	testing.expect_value(t, gtest_chat_count(bobby, "hello commies", false), 0)
	testing.expect_value(t, gtest_chat_count(dan, "hello commies", false), 0)
	if m, found := gtest_find_chat(cara, "hello commies"); found {
		testing.expect(t, strings.has_prefix(utils.short_string_text(&m.text), "[faction] "), "the faction line is prefixed")
		if slot, has := m.slot.?; has do testing.expect_value(t, slot, alice.slot)
	} else {
		testing.expect(t, false, "Cara heard the faction line")
	}
	testing.expect_value(t, gtest_social_count(&sv.gather.db, "channel = 'faction'"), i64(1))
	_, faction_text, faction_text_ok := gtest_scalar(&sv.gather.db, "SELECT text FROM social_messages WHERE channel = 'faction' ORDER BY id DESC LIMIT 1", nil)
	testing.expect(t, faction_text_ok)
	testing.expect_value(t, faction_text, "hello commies")
	_, faction_name, faction_name_ok := gtest_scalar(&sv.gather.db, "SELECT faction FROM social_messages WHERE channel = 'faction' ORDER BY id DESC LIMIT 1", nil)
	testing.expect(t, faction_name_ok)
	testing.expect_value(t, faction_name, "communists")
	faction_sender, _, faction_sender_ok := gtest_scalar(&sv.gather.db, "SELECT sender_account_id FROM social_messages WHERE channel = 'faction' ORDER BY id DESC LIMIT 1", nil)
	testing.expect(t, faction_sender_ok)
	testing.expect_value(t, faction_sender, ids[0])
	faction_nulls, _, faction_nulls_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM social_messages WHERE channel = 'faction' AND clan_id IS NULL AND target_account_id IS NULL", nil)
	testing.expect(t, faction_nulls_ok)
	testing.expect_value(t, faction_nulls, i64(1))

	// /FA is the same command; the first word is case-insensitive.
	gtest_say(cara, "/FA from cara")
	gtest_pump(sv, live[:], 10)
	testing.expect_value(t, gtest_chat_count(alice, "from cara", true), 1)
	testing.expect_value(t, gtest_chat_count(cara, "from cara", true), 1)
	testing.expect_value(t, gtest_chat_count(bobby, "from cara", false), 0)
	testing.expect_value(t, gtest_chat_count(dan, "from cara", false), 0)

	// The Fascist's faction chat reaches only the Fascists (Bobby's own echo).
	gtest_say(bobby, "/faction fascist only")
	gtest_pump(sv, live[:], 10)
	testing.expect_value(t, gtest_chat_count(bobby, "fascist only", true), 1)
	testing.expect_value(t, gtest_chat_count(alice, "fascist only", false), 0)
	testing.expect_value(t, gtest_chat_count(cara, "fascist only", false), 0)
	testing.expect_value(t, gtest_chat_count(dan, "fascist only", false), 0)
	testing.expect_value(t, gtest_social_count(&sv.gather.db, "channel = 'faction'"), i64(3))

	// Dan has no faction, and an empty message is refused: neither writes a row.
	gtest_say(dan, "/faction needs faction")
	gtest_say(alice, "/faction")
	gtest_say(alice, "/fa   ")
	gtest_pump(sv, live[:], 10)
	testing.expect(t, gtest_chat_text_has(dan, "Choose a faction on the Social page before using faction chat."), "a player without a faction is refused")
	testing.expect(t, gtest_chat_text_has(alice, "Usage: /faction <message>"), "an empty faction message is refused")
	testing.expect_value(t, gtest_social_count(&sv.gather.db, "channel = 'faction'"), i64(3))
	testing.expect_value(t, gtest_chat_count(dan, "needs faction", false), 0)

	// A menu-origin row from an online sender is player-coloured and goes to that faction.
	if gtest_seed_social_message(&sv.gather.db, "faction", "communists", 0, ids[2], 0, "menu online note", now) == 0 {
		testing.expect(t, false, "seed the online menu faction row")
	}
	gtest_pump(sv, live[:], 10)
	for c in ([2]^GTest_Client{alice, cara}) do testing.expectf(t, gtest_chat_count(c, "menu online note", true) == 1, "%s heard the online menu faction line", c.name)
	testing.expect_value(t, gtest_chat_count(bobby, "menu online note", false), 0)
	testing.expect_value(t, gtest_chat_count(dan, "menu online note", false), 0)
	if m, found := gtest_find_chat(cara, "menu online note"); found {
		if slot, has := m.slot.?; has do testing.expect_value(t, slot, cara.slot)
		testing.expect_value(t, utils.short_string_text(&m.text), "[faction] menu online note")
	} else {
		testing.expect(t, false, "Cara heard the online menu faction line")
	}

	// A menu-origin row from an offline sender is a server .Game line with the username.
	if gtest_seed_social_message(&sv.gather.db, "faction", "communists", 0, ids[4], 0, "menu offline note", now) == 0 {
		testing.expect(t, false, "seed the offline menu faction row")
	}
	gtest_pump(sv, live[:], 10)
	for c in ([2]^GTest_Client{alice, cara}) {
		m, found := gtest_find_chat(c, "menu offline note")
		testing.expectf(t, found, "%s heard the offline menu faction line", c.name)
		if found {
			testing.expect(t, m.slot == nil, "an offline sender has no player slot")
			testing.expect_value(t, m.kind, net.Chat_Kind.Game)
			testing.expect_value(t, utils.short_string_text(&m.text), "[faction] Eve: menu offline note")
		}
	}
	testing.expect_value(t, gtest_chat_count(bobby, "menu offline note", false), 0)
	testing.expect_value(t, gtest_chat_count(dan, "menu offline note", false), 0)
	testing.expect_value(t, gtest_social_count(&sv.gather.db, "channel = 'faction'"), i64(5))
}

// Direct messages: /w, /pm and /msg store a DM row for a friend and the poll delivers it
// to the target and the sender's echo. Self, unknown, non-friend and empty messages are
// refused without a row; an offline friend's copy stays in the table.
@(test)
gather_social_dm_chat :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_dm_chat_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	// Alice is friends with Bobby and with the offline Dan; Cara is not her friend.
	names := [4]string{"Alice", "Bobby", "Cara", "Dan"}
	tokens := [4]string{"wa1", "wb2", "wc3", "wd4"}
	ids: [4]i64
	for i in 0 ..< 4 {
		ids[i] = gtest_seed_account(&db, names[i], tokens[i], 1000, now)
		testing.expectf(t, ids[i] != 0, "seed %s", names[i])
	}
	if !gtest_seed_friends(&db, ids[0], ids[1], now) do testing.expect(t, false, "seed Alice and Bobby as friends")
	if !gtest_seed_friends(&db, ids[0], ids[3], now) do testing.expect(t, false, "seed Alice and Dan as friends")
	gather_db_close(&db)

	config: res.Server_Config
	sv := gtest_start_gather(t, &config, GATHER_TEST_PORT_11, db_path)
	defer free(sv)
	defer server_destroy(sv)

	clients: [3]^GTest_Client
	for i in 0 ..< 3 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], GATHER_TEST_PORT_11), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([dynamic]^GTest_Client)
	defer delete(live)
	for c in clients do append(&live, c)
	testing.expect(t, gtest_clients_ready(sv, live[:], true), "the three online accounts connected")
	alice, bobby, cara := clients[0], clients[1], clients[2]
	for c in live do gtest_no_chat_flood(sv, c.slot)

	// /w: delivers to Bobby and the sender's echo, not to Cara.
	gtest_say(alice, "/w Bobby hello bobby")
	gtest_pump(sv, live[:], 10)
	testing.expect_value(t, gtest_chat_count(alice, "hello bobby", true), 1)
	testing.expect_value(t, gtest_chat_count(bobby, "hello bobby", true), 1)
	testing.expect_value(t, gtest_chat_count(cara, "hello bobby", false), 0)
	for c in ([2]^GTest_Client{alice, bobby}) {
		m, found := gtest_find_chat(c, "hello bobby")
		testing.expectf(t, found, "%s heard the direct message", c.name)
		if found {
			if slot, has := m.slot.?; has do testing.expect_value(t, slot, alice.slot)
			testing.expect_value(t, utils.short_string_text(&m.text), "[DM] hello bobby")
		}
	}
	testing.expect_value(t, gtest_social_count(&sv.gather.db, "channel = 'dm'"), i64(1))
	_, dm_text, dm_text_ok := gtest_scalar(&sv.gather.db, "SELECT text FROM social_messages WHERE channel = 'dm' ORDER BY id DESC LIMIT 1", nil)
	testing.expect(t, dm_text_ok)
	testing.expect_value(t, dm_text, "hello bobby")
	dm_sender, _, dm_sender_ok := gtest_scalar(&sv.gather.db, "SELECT sender_account_id FROM social_messages WHERE channel = 'dm' ORDER BY id DESC LIMIT 1", nil)
	testing.expect(t, dm_sender_ok)
	testing.expect_value(t, dm_sender, ids[0])
	dm_target, _, dm_target_ok := gtest_scalar(&sv.gather.db, "SELECT target_account_id FROM social_messages WHERE channel = 'dm' ORDER BY id DESC LIMIT 1", nil)
	testing.expect(t, dm_target_ok)
	testing.expect_value(t, dm_target, ids[1])
	dm_nulls, _, dm_nulls_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM social_messages WHERE channel = 'dm' AND faction = '' AND clan_id IS NULL AND target_account_id IS NOT NULL", nil)
	testing.expect(t, dm_nulls_ok)
	testing.expect_value(t, dm_nulls, i64(1))

	// The target username is found in any case; /pm and /msg are the same command.
	gtest_say(alice, "/w bobby lower case")
	gtest_pump(sv, live[:], 10)
	testing.expect_value(t, gtest_chat_count(bobby, "lower case", true), 1)
	testing.expect_value(t, gtest_chat_count(alice, "lower case", true), 1)
	gtest_say(alice, "/pm BoBbY pm alias")
	gtest_pump(sv, live[:], 10)
	testing.expect_value(t, gtest_chat_count(bobby, "pm alias", true), 1)
	gtest_say(alice, "/msg Bobby msg alias")
	gtest_pump(sv, live[:], 10)
	testing.expect_value(t, gtest_chat_count(bobby, "msg alias", true), 1)
	testing.expect_value(t, gtest_social_count(&sv.gather.db, "channel = 'dm'"), i64(4))
	testing.expect_value(t, gtest_chat_count(cara, "lower case", false), 0)
	testing.expect_value(t, gtest_chat_count(cara, "pm alias", false), 0)
	testing.expect_value(t, gtest_chat_count(cara, "msg alias", false), 0)

	// Empty target/message, unknown account, self and non-friend are refused with no row.
	gtest_say(alice, "/w")
	gtest_say(alice, "/w Bobby")
	gtest_say(alice, "/w Bobby   ")
	gtest_say(alice, "/w Nobody hello")
	gtest_say(alice, "/w Alice self note")
	gtest_say(alice, "/w alice self lower")
	gtest_say(alice, "/w Cara friendless note")
	gtest_pump(sv, live[:], 10)
	testing.expect(t, gtest_chat_text_has(alice, "Usage: /w <username> <message>"), "an empty direct message is refused")
	testing.expect(t, gtest_chat_text_has(alice, "No account named Nobody."), "an unknown target is refused")
	testing.expect(t, gtest_chat_text_has(alice, "You can't send a direct message to yourself."), "a self message is refused")
	testing.expect(t, gtest_chat_text_has(alice, "Cara isn't on your friends list."), "a non-friend is refused")
	testing.expect_value(t, gtest_chat_count(cara, "friendless note", false), 0)
	testing.expect_value(t, gtest_chat_count(alice, "friendless note", false), 0)
	testing.expect_value(t, gtest_chat_count(alice, "self note", false), 0)
	testing.expect_value(t, gtest_social_count(&sv.gather.db, "channel = 'dm'"), i64(4))

	// An offline friend still gets the row, to read on the Social page; the sender's echo
	// arrives in game and nobody else sees it.
	gtest_say(alice, "/w Dan offline note")
	gtest_pump(sv, live[:], 10)
	testing.expect_value(t, gtest_chat_count(alice, "offline note", true), 1)
	testing.expect_value(t, gtest_chat_count(bobby, "offline note", false), 0)
	testing.expect_value(t, gtest_chat_count(cara, "offline note", false), 0)
	offline_dm, _, offline_dm_ok := gtest_scalar(&sv.gather.db, "SELECT target_account_id FROM social_messages WHERE channel = 'dm' AND text = 'offline note'", nil)
	testing.expect(t, offline_dm_ok)
	testing.expect_value(t, offline_dm, ids[3])
	testing.expect_value(t, gtest_social_count(&sv.gather.db, "channel = 'dm'"), i64(5))
	// No duplicate delivery on later ticks.
	gtest_pump(sv, live[:], 12)
	testing.expect_value(t, gtest_chat_count(alice, "offline note", true), 1)
	testing.expect_value(t, gtest_chat_count(bobby, "hello bobby", true), 1)

	// /dm (and /deathmatch) is still the waiting-room deathmatch toggle, not a DM command.
	gtest_say(alice, "/dm")
	gtest_pump(sv, live[:], 8)
	testing.expect(t, sv.players[alice.slot].dm_joined, "/dm still joins the deathmatch waiting room")
	gtest_say(alice, "/dm")
	gtest_pump(sv, live[:], 8)
	testing.expect(t, !sv.players[alice.slot].dm_joined, "/dm still leaves the deathmatch waiting room")
	testing.expect_value(t, gtest_social_count(&sv.gather.db, "channel = 'dm'"), i64(5))
}

// The social poll: old rows are not replayed, rows inserted by the platform while nobody is
// online are consumed without delivery, and menu-origin faction/clan/DM rows reach only the
// online players who may see them, with the sender's echo and the offline-sender format.
@(test)
gather_social_poll :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_social_poll_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	// Alice, Bobby and the offline Eve are Communists in the Comrades clan; Cara is a
	// Fascist with no clan; Dan has neither. Alice and Bobby are friends.
	names := [5]string{"Alice", "Bobby", "Cara", "Dan", "Eve"}
	tokens := [5]string{"pa1", "pb2", "pc3", "pd4", "pe5"}
	ids: [5]i64
	for i in 0 ..< 5 {
		ids[i] = gtest_seed_account(&db, names[i], tokens[i], 1000, now)
		testing.expectf(t, ids[i] != 0, "seed %s", names[i])
	}
	testing.expect(t, gtest_seed_faction(&db, ids[0], "communists", now), "Alice's faction")
	testing.expect(t, gtest_seed_faction(&db, ids[1], "communists", now), "Bobby's faction")
	testing.expect(t, gtest_seed_faction(&db, ids[2], "fascists", now), "Cara's faction")
	testing.expect(t, gtest_seed_faction(&db, ids[4], "communists", now), "Eve's faction")
	clan_id, clan_ok := gtest_seed_clan(&db, "Comrades", "CMD", ids[0], []i64{ids[0], ids[1], ids[4]}, now)
	if !clan_ok do testing.expect(t, false, "seed the Comrades clan")
	if !gtest_seed_friends(&db, ids[0], ids[1], now) do testing.expect(t, false, "seed Alice and Bobby as friends")

	// Old rows, before the server opens the database: none may be replayed.
	old_faction := gtest_seed_social_message(&db, "faction", "communists", 0, ids[4], 0, "old faction line", now)
	old_clan := gtest_seed_social_message(&db, "clan", "", clan_id, ids[4], 0, "old clan line", now)
	old_dm := gtest_seed_social_message(&db, "dm", "", 0, ids[0], ids[1], "old dm line", now)
	testing.expect(t, old_faction != 0 && old_clan != 0 && old_dm != 0, "seed the old rows")
	old_last := old_dm
	gather_db_close(&db)

	config: res.Server_Config
	sv := gtest_start_gather(t, &config, GATHER_TEST_PORT_12, db_path)
	defer free(sv)
	defer server_destroy(sv)
	testing.expect_value(t, sv.gather.social_last_id, old_last)

	// A second connection is the platform writing while the server runs. A row inserted
	// while nobody is online is consumed by the poll and not shown to later joiners.
	writer, writer_ok := gather_db_open(db_path)
	testing.expect(t, writer_ok, "open the platform-side database connection")
	defer gather_db_close(&writer)
	pre := gtest_seed_social_message(&writer, "faction", "communists", 0, ids[4], 0, "before join line", now)
	if pre == 0 do testing.expect(t, false, "seed the pre-join row")
	gtest_pump(sv, nil, 6)
	testing.expect_value(t, sv.gather.social_last_id, pre)

	clients: [4]^GTest_Client
	for i in 0 ..< 4 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], GATHER_TEST_PORT_12), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([dynamic]^GTest_Client)
	defer delete(live)
	for c in clients do append(&live, c)
	testing.expect(t, gtest_clients_ready(sv, live[:], true), "all four connected")
	alice, bobby, cara, dan := clients[0], clients[1], clients[2], clients[3]
	gtest_pump(sv, live[:], 10)
	for c in live {
		testing.expectf(t, gtest_chat_count(c, "old faction line", false) == 0, "%s was not replayed an old faction row", c.name)
		testing.expectf(t, gtest_chat_count(c, "old clan line", false) == 0, "%s was not replayed an old clan row", c.name)
		testing.expectf(t, gtest_chat_count(c, "old dm line", false) == 0, "%s was not replayed an old DM row", c.name)
		testing.expectf(t, gtest_chat_count(c, "before join line", false) == 0, "%s was not sent a row from before it joined", c.name)
	}

	// Menu-origin rows, written as the platform's POST /api/social/chat would.
	m1 := gtest_seed_social_message(&writer, "faction", "fascists", 0, ids[2], 0, "menu faction online", now)
	m2 := gtest_seed_social_message(&writer, "faction", "communists", 0, ids[4], 0, "menu faction offline", now)
	m3 := gtest_seed_social_message(&writer, "clan", "", clan_id, ids[0], 0, "menu clan online", now)
	m4 := gtest_seed_social_message(&writer, "clan", "", clan_id, ids[4], 0, "menu clan offline", now)
	m5 := gtest_seed_social_message(&writer, "dm", "", 0, ids[0], ids[1], "menu dm online", now)
	m6 := gtest_seed_social_message(&writer, "dm", "", 0, ids[4], ids[0], "menu dm offline", now)
	m7 := gtest_seed_social_message(&writer, "dm", "", 0, ids[0], ids[4], "menu dm to offline", now)
	m8 := gtest_seed_social_message(&writer, "faction", "fascists", 0, ids[2], 0, "menu fascist only", now)
	if m1 == 0 || m2 == 0 || m3 == 0 || m4 == 0 || m5 == 0 || m6 == 0 || m7 == 0 || m8 == 0 {
		testing.expect(t, false, "seed the menu-origin rows")
	}
	gtest_pump(sv, live[:], 12)
	testing.expect_value(t, sv.gather.social_last_id, m8)

	// Alice (Communist, Comrades): faction offline, both clan lines, her DM echo/target and
	// Eve's DM to her; not Cara's Fascist lines and not the DM she isn't in.
	testing.expect_value(t, gtest_chat_count(alice, "menu faction online", false), 0)
	testing.expect_value(t, gtest_chat_count(alice, "menu fascist only", false), 0)
	testing.expect_value(t, gtest_chat_count(alice, "menu faction offline", false), 1)
	testing.expect_value(t, gtest_chat_count(alice, "menu clan online", true), 1)
	testing.expect_value(t, gtest_chat_count(alice, "menu clan offline", false), 1)
	testing.expect_value(t, gtest_chat_count(alice, "menu dm online", true), 1)
	testing.expect_value(t, gtest_chat_count(alice, "menu dm offline", false), 1)
	testing.expect_value(t, gtest_chat_count(alice, "menu dm to offline", true), 1)
	// Online sender: player-coloured, no sender name in the text (the client shows it).
	if m, found := gtest_find_chat(alice, "menu clan online"); found {
		if slot, has := m.slot.?; has do testing.expect_value(t, slot, alice.slot)
		testing.expect_value(t, utils.short_string_text(&m.name), "Alice")
		testing.expect_value(t, utils.short_string_text(&m.text), "[clan] menu clan online")
	} else {
		testing.expect(t, false, "Alice heard the online menu clan line")
	}
	if m, found := gtest_find_chat(alice, "menu dm online"); found {
		if slot, has := m.slot.?; has do testing.expect_value(t, slot, alice.slot)
		testing.expect_value(t, utils.short_string_text(&m.text), "[DM] menu dm online")
	} else {
		testing.expect(t, false, "Alice heard the online menu DM echo")
	}
	if m, found := gtest_find_chat(alice, "menu dm to offline"); found {
		if slot, has := m.slot.?; has do testing.expect_value(t, slot, alice.slot)
		testing.expect_value(t, utils.short_string_text(&m.text), "[DM] menu dm to offline")
	} else {
		testing.expect(t, false, "Alice heard her DM to the offline friend")
	}
	// Offline sender: a server .Game line with the sender's username.
	if m, found := gtest_find_chat(alice, "menu faction offline"); found {
		testing.expect(t, m.slot == nil, "an offline sender has no player slot")
		testing.expect_value(t, m.kind, net.Chat_Kind.Game)
		testing.expect_value(t, utils.short_string_text(&m.text), "[faction] Eve: menu faction offline")
	} else {
		testing.expect(t, false, "Alice heard the offline menu faction line")
	}
	if m, found := gtest_find_chat(alice, "menu clan offline"); found {
		testing.expect(t, m.slot == nil, "an offline sender has no player slot")
		testing.expect_value(t, m.kind, net.Chat_Kind.Game)
		testing.expect_value(t, utils.short_string_text(&m.text), "[clan] Eve: menu clan offline")
	} else {
		testing.expect(t, false, "Alice heard the offline menu clan line")
	}
	if m, found := gtest_find_chat(alice, "menu dm offline"); found {
		testing.expect(t, m.slot == nil, "an offline sender has no player slot")
		testing.expect_value(t, m.kind, net.Chat_Kind.Game)
		testing.expect_value(t, utils.short_string_text(&m.text), "[DM] Eve: menu dm offline")
	} else {
		testing.expect(t, false, "Alice heard Eve's offline DM to her")
	}

	// Bobby: the Communist faction line, the clan lines, the DM to him; not the other DM.
	testing.expect_value(t, gtest_chat_count(bobby, "menu faction online", false), 0)
	testing.expect_value(t, gtest_chat_count(bobby, "menu fascist only", false), 0)
	testing.expect_value(t, gtest_chat_count(bobby, "menu faction offline", false), 1)
	testing.expect_value(t, gtest_chat_count(bobby, "menu clan online", true), 1)
	testing.expect_value(t, gtest_chat_count(bobby, "menu clan offline", false), 1)
	testing.expect_value(t, gtest_chat_count(bobby, "menu dm online", true), 1)
	testing.expect_value(t, gtest_chat_count(bobby, "menu dm offline", false), 0)
	testing.expect_value(t, gtest_chat_count(bobby, "menu dm to offline", false), 0)

	// Cara (Fascist, no clan): only the Fascist faction lines.
	testing.expect_value(t, gtest_chat_count(cara, "menu faction online", true), 1)
	testing.expect_value(t, gtest_chat_count(cara, "menu fascist only", true), 1)
	testing.expect_value(t, gtest_chat_count(cara, "menu faction offline", false), 0)
	testing.expect_value(t, gtest_chat_count(cara, "menu clan online", false), 0)
	testing.expect_value(t, gtest_chat_count(cara, "menu clan offline", false), 0)
	testing.expect_value(t, gtest_chat_count(cara, "menu dm online", false), 0)
	testing.expect_value(t, gtest_chat_count(cara, "menu dm offline", false), 0)
	if m, found := gtest_find_chat(cara, "menu faction online"); found {
		if slot, has := m.slot.?; has do testing.expect_value(t, slot, cara.slot)
		testing.expect_value(t, utils.short_string_text(&m.text), "[faction] menu faction online")
	} else {
		testing.expect(t, false, "Cara heard her own menu faction line")
	}

	// Dan (no faction, no clan, no friends): none of the menu-origin lines.
	dan_needles := [8]string{"menu faction online", "menu faction offline", "menu clan online", "menu clan offline", "menu dm online", "menu dm offline", "menu dm to offline", "menu fascist only"}
	for needle in dan_needles {
		testing.expectf(t, gtest_chat_count(dan, needle, false) == 0, "Dan heard nothing of %s", needle)
	}

	// No row was delivered twice on later ticks.
	testing.expect_value(t, gtest_social_count(&sv.gather.db, "1 = 1"), i64(12))
	gtest_pump(sv, live[:], 15)
	testing.expect_value(t, gtest_chat_count(alice, "menu clan online", true), 1)
	testing.expect_value(t, gtest_chat_count(alice, "menu dm offline", false), 1)
	testing.expect_value(t, gtest_chat_count(bobby, "menu dm online", true), 1)
	testing.expect_value(t, gtest_chat_count(cara, "menu faction online", true), 1)
	testing.expect_value(t, gtest_chat_count(dan, "menu clan online", false), 0)
}

// ---------------------------------------------------------------------------------
// Clan and friend gather queues

// A clan queue started by one member takes only that clan's members; the mode stays when
// the host leaves (the next queued member hosts); six start the gather and reset the mode.
@(test)
gather_clan_queue :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_clan_queue_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	names := [8]string{"C1", "C2", "C3", "C4", "C5", "C6", "C7", "Outsider"}
	tokens := [8]string{"c1t", "c2t", "c3t", "c4t", "c5t", "c6t", "c7t", "xt"}
	ids: [8]i64
	for i in 0 ..< 8 {
		ids[i] = gtest_seed_account(&db, names[i], tokens[i], 1000, now)
		testing.expectf(t, ids[i] != 0, "seed %s", names[i])
	}
	if _, clan_ok := gtest_seed_clan(&db, "Comrades", "CMD", ids[0], ids[:7], now); !clan_ok {
		testing.expect(t, false, "seed the clan with its seven members")
	}
	gather_db_close(&db)

	config: res.Server_Config
	sv := gtest_start_gather(t, &config, GATHER_TEST_PORT_6, db_path)
	defer free(sv)
	defer server_destroy(sv)

	clients: [8]^GTest_Client
	for i in 0 ..< 8 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], GATHER_TEST_PORT_6), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([dynamic]^GTest_Client)
	defer delete(live)
	for c in clients do append(&live, c)
	testing.expect(t, gtest_clients_ready(sv, live[:], true), "all eight connected")
	c1, c2, x := clients[0], clients[1], clients[7]

	// The empty queue is open, with no host or clan, and anyone may join it.
	for c in live {
		testing.expect_value(t, c.state.queue_kind, net.Gather_Queue_Kind.Open)
		testing.expect_value(t, c.state.queue_host.length, u8(0))
		testing.expect_value(t, c.state.queue_clan.length, u8(0))
		testing.expectf(t, c.state.queue_eligible, "%s may join the empty queue", c.name)
	}
	testing.expect(t, c1.state.can_clan_queue, "a clan member can start a clan queue")
	testing.expect(t, !c1.state.can_friend_queue, "a clan member with no friends has no friend queue")
	testing.expect(t, !x.state.can_clan_queue && !x.state.can_friend_queue, "the outsider has neither")

	// An open queue already started: the clan and friend join actions are refused, and
	// the host is its first player.
	gtest_action(c1, .Join_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_count, 1)
	testing.expect_value(t, c1.state.queue_kind, net.Gather_Queue_Kind.Open)
	testing.expect_value(t, utils.short_string_text(&c1.state.queue_host), "C1")
	testing.expect(t, x.state.queue_eligible, "the open queue takes anyone")
	gtest_action(x, .Join_Clan_Queue, 0)
	gtest_action(x, .Join_Friend_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_count, 1)
	testing.expect(t, gtest_chat_text_has(x, "The queue is open."), "clan/friend join is refused while the queue is open")
	// Emptying the queue resets it to Open/empty.
	gtest_action(c1, .Leave_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_count, 0)
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Open)
	testing.expect_value(t, c1.state.queue_host.length, u8(0))

	// C1 starts a clan queue from empty: the mode, host and clan are told to everyone.
	gtest_action(c1, .Join_Clan_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Clan)
	testing.expect_value(t, sv.gather.queue_count, 1)
	testing.expect_value(t, c1.state.queue_kind, net.Gather_Queue_Kind.Clan)
	testing.expect_value(t, utils.short_string_text(&c1.state.queue_host), "C1")
	testing.expect_value(t, utils.short_string_text(&c1.state.queue_clan), "Comrades")
	testing.expect(t, c2.state.queue_eligible, "a clanmate may join the clan queue")
	testing.expect(t, !x.state.queue_eligible, "the outsider may not join the clan queue")
	gtest_action(c2, .Join_Clan_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_count, 2)

	// The outsider is refused whichever action it tries.
	gtest_action(x, .Join_Clan_Queue, 0)
	gtest_action(x, .Join_Queue, 0)
	gtest_action(x, .Join_Friend_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_count, 2)
	testing.expect(t, gtest_chat_text_has(x, "only for members of Comrades"), "the outsider is told the clan's name")
	testing.expect(t, gtest_chat_text_has(x, "A clan queue is active."), "a wrong-mode action is refused")

	// The host leaving promotes the next queued member; the mode and clan stay.
	gtest_action(c1, .Leave_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_count, 1)
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Clan)
	testing.expect_value(t, utils.short_string_text(&c2.state.queue_host), "C2")
	testing.expect_value(t, utils.short_string_text(&c2.state.queue_clan), "Comrades")

	// Five more members join (C2 is already queued): the sixth starts the gather.
	gtest_action(c2, .Join_Clan_Queue, 0) // already queued: ignored
	for i in 2 ..< 7 do gtest_action(clients[i], .Join_Clan_Queue, 0)
	for _ in 0 ..< 120 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.active do break
	}
	testing.expect(t, sv.gather.active, "six clan members start the gather")
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Vote)
	testing.expect_value(t, sv.gather.roster_count, 6)
	// The queue mode is reset by the gather starting.
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Open)
	testing.expect_value(t, sv.gather.queue_count, 0)
	testing.expect_value(t, sv.gather.queue_clan.length, u8(0))
	testing.expect_value(t, sv.gather.queue_clan_id, i64(0))
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, c1.state.queue_kind, net.Gather_Queue_Kind.Open)
	testing.expect_value(t, c1.state.queue_host.length, u8(0))
	testing.expect_value(t, c1.state.queue_clan.length, u8(0))
	testing.expect(t, !c1.state.queue_eligible, "the queue is closed while the gather is played")
	// The roster is C2..C7: C1 left the queue before the gather formed.
	expected_members := [6]string{"C2", "C3", "C4", "C5", "C6", "C7"}
	for expected in expected_members {
		found := false
		for s in sv.gather.roster {
			if utils.short_string_text(&sv.players[s].name) == expected do found = true
		}
		testing.expectf(t, found, "%s is in the gather", expected)
	}
}

// A friend queue started by the host takes only friends of the current host (first queued
// player): the host leaving promotes the next queued friend, and only that friend's friends
// may join after. Six start the gather and reset the mode.
@(test)
gather_friend_queue :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_friend_queue_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	// Host is friends with F1..F6 and Nate; F1 is friends with F2..F6; Nate is friends
	// with Host alone; Oscar has no friends.
	names := [9]string{"Host", "F1", "F2", "F3", "F4", "F5", "F6", "Nate", "Oscar"}
	tokens := [9]string{"h1", "f1", "f2", "f3", "f4", "f5", "f6", "n1", "o1"}
	ids: [9]i64
	for i in 0 ..< 9 {
		ids[i] = gtest_seed_account(&db, names[i], tokens[i], 1000, now)
		testing.expectf(t, ids[i] != 0, "seed %s", names[i])
	}
	for i in 1 ..< 7 {
		if !gtest_seed_friends(&db, ids[0], ids[i], now) {
			testing.expectf(t, false, "seed Host and %s as friends", names[i])
		}
	}
	if !gtest_seed_friends(&db, ids[0], ids[7], now) {
		testing.expect(t, false, "seed Host and Nate as friends")
	}
	for i in 2 ..< 7 {
		if !gtest_seed_friends(&db, ids[1], ids[i], now) {
			testing.expectf(t, false, "seed F1 and %s as friends", names[i])
		}
	}
	gather_db_close(&db)

	config: res.Server_Config
	sv := gtest_start_gather(t, &config, GATHER_TEST_PORT_7, db_path)
	defer free(sv)
	defer server_destroy(sv)

	clients: [9]^GTest_Client
	for i in 0 ..< 9 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], GATHER_TEST_PORT_7), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([dynamic]^GTest_Client)
	defer delete(live)
	for c in clients do append(&live, c)
	testing.expect(t, gtest_clients_ready(sv, live[:], true), "all nine connected")
	host, f1, f2, nate, oscar := clients[0], clients[1], clients[2], clients[7], clients[8]

	testing.expect(t, host.state.can_friend_queue, "the host has friends")
	testing.expect(t, nate.state.can_friend_queue, "Nate has a friend")
	testing.expect(t, !oscar.state.can_friend_queue, "Oscar has no friends")
	for c in live do testing.expectf(t, !c.state.can_clan_queue, "%s is in no clan", c.name)

	// The host starts a friend queue from empty: host, no clan, and only the host's
	// friends are eligible.
	gtest_action(host, .Join_Friend_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Friends)
	testing.expect_value(t, sv.gather.queue_count, 1)
	testing.expect_value(t, host.state.queue_kind, net.Gather_Queue_Kind.Friends)
	testing.expect_value(t, utils.short_string_text(&host.state.queue_host), "Host")
	testing.expect_value(t, host.state.queue_clan.length, u8(0))
	testing.expect(t, f1.state.queue_eligible, "the host's friend may join")
	testing.expect(t, nate.state.queue_eligible, "another of the host's friends may join")
	testing.expect(t, !oscar.state.queue_eligible, "a non-friend may not join")

	// Oscar, not the host's friend, is refused whichever action he tries.
	testing.expect_value(t, gtest_chat_count(oscar, "only for Host's friends", false), 0)
	gtest_action(oscar, .Join_Friend_Queue, 0)
	gtest_action(oscar, .Join_Clan_Queue, 0)
	gtest_action(oscar, .Join_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_count, 1)
	testing.expect(t, gtest_chat_text_has(oscar, "only for Host's friends"), "the non-friend is told whose friends may join")
	testing.expect(t, gtest_chat_text_has(oscar, "A friend queue is active."), "a wrong-mode action is refused")

	// F1 joins; the host leaves and F1 becomes the host, mode staying Friends. Nate is a
	// friend of Host alone, so he can't join F1's queue; F2 (F1's friend) can.
	gtest_action(f1, .Join_Friend_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_count, 2)
	gtest_action(host, .Leave_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_count, 1)
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Friends)
	testing.expect_value(t, utils.short_string_text(&f1.state.queue_host), "F1")
	testing.expect(t, f2.state.queue_eligible, "F1's friend may join the new host's queue")
	testing.expect(t, !nate.state.queue_eligible, "Nate isn't F1's friend")
	testing.expect(t, !oscar.state.queue_eligible, "Oscar isn't F1's friend either")
	gtest_action(nate, .Join_Friend_Queue, 0)
	gtest_action(oscar, .Join_Friend_Queue, 0)
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.queue_count, 1)
	testing.expect(t, gtest_chat_text_has(nate, "only for F1's friends"), "Nate is told the new host's name")

	// F2..F6 join F1: the sixth starts the gather.
	for i in 2 ..< 7 do gtest_action(clients[i], .Join_Friend_Queue, 0)
	for _ in 0 ..< 120 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.active do break
	}
	testing.expect(t, sv.gather.active, "six friends start the gather")
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Vote)
	testing.expect_value(t, sv.gather.roster_count, 6)
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Open)
	testing.expect_value(t, sv.gather.queue_count, 0)
	testing.expect_value(t, sv.gather.queue_clan.length, u8(0))
	expected_friends := [6]string{"F1", "F2", "F3", "F4", "F5", "F6"}
	for expected in expected_friends {
		found := false
		for s in sv.gather.roster {
			if utils.short_string_text(&sv.players[s].name) == expected do found = true
		}
		testing.expectf(t, found, "%s is in the gather", expected)
	}
}

// ---------------------------------------------------------------------------------
// Per-player pause (!p / !up)

// In the waiting-room deathmatch: a player's pause stands (the DM count check doesn't undo
// it), only the pauser may unpause, one pause per player per round, a second player can't
// pause a paused game, a joiner hears the current pause, an admin overrides and clears the
// owner, and the pauser leaving unpauses.
@(test)
gather_pause_dm :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_pause_dm_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	names := [6]string{"P0", "P1", "P2", "P3", "P4", "P5"}
	tokens := [6]string{"p0t", "p1t", "p2t", "p3t", "p4t", "p5t"}
	for i in 0 ..< 6 {
		testing.expectf(t, gtest_seed_account(&db, names[i], tokens[i], 1000, now) != 0, "seed %s", names[i])
	}
	gather_db_close(&db)

	config: res.Server_Config
	sv := gtest_start_gather(t, &config, GATHER_TEST_PORT_8, db_path)
	defer free(sv)
	defer server_destroy(sv)
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Idle)
	testing.expect(t, server_paused(sv), "the idle deathmatch starts paused with nobody in")

	clients: [5]^GTest_Client
	for i in 0 ..< 5 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], GATHER_TEST_PORT_8), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([dynamic]^GTest_Client)
	defer delete(live)
	for c in clients do append(&live, c)
	testing.expect(t, gtest_clients_ready(sv, live[:], true), "all five connected")
	p0, p1, p2, p3 := clients[0], clients[1], clients[2], clients[3]

	// Three players opt into the waiting-room deathmatch: it plays.
	gtest_action(p0, .Join_Deathmatch, 0)
	gtest_action(p1, .Join_Deathmatch, 0)
	gtest_action(p2, .Join_Deathmatch, 0)
	for _ in 0 ..< 60 {
		gtest_pump(sv, live[:], 1)
		if !server_paused(sv) do break
	}
	testing.expect(t, !server_paused(sv), "three players in the waiting room play")

	// !p pauses the deathmatch and everyone is sent Msg_Pause naming the pauser.
	gtest_say(p0, "!p")
	gtest_pump(sv, live[:], 8)
	testing.expect(t, server_paused(sv), "!p pauses the deathmatch")
	owner, has_owner := sv.pause_owner.?
	testing.expect(t, has_owner && owner == p0.slot, "P0 owns the pause")
	for c in live {
		testing.expectf(t, c.pauses >= 1, "%s received the pause message", c.name)
		testing.expectf(t, c.pause.paused && c.pause.by_slot == u8(p0.slot) && utils.short_string_text(&c.pause.by_name) == "P0", "%s sees who paused", c.name)
	}
	testing.expect(t, gtest_chat_text_has(p3, "Game paused by P0"), "everyone hears who paused")

	// The DM count check (>= 2 players) must not undo the player's pause, and the clock stands.
	held := sv.game.round.time_left
	gtest_pump(sv, live[:], 30)
	testing.expect(t, server_paused(sv), "the deathmatch stays paused with three players in")
	testing.expect_value(t, sv.game.round.time_left, held)
	testing.expect(t, sv.pause_owner != nil, "the player pause still owns it")

	// A second player can't pause a paused game and is told who did.
	pauses_before := p1.pauses
	gtest_say(p1, "!p")
	gtest_pump(sv, live[:], 8)
	testing.expect(t, server_paused(sv), "a second player can't pause a paused game")
	testing.expect(t, gtest_chat_text_has(p1, "already paused by P0"), "the second player is told who paused")
	testing.expect_value(t, p1.pauses, pauses_before)

	// Only the pauser may unpause.
	gtest_say(p1, "!up")
	gtest_pump(sv, live[:], 8)
	testing.expect(t, server_paused(sv), "only the pauser can unpause")
	testing.expect(t, gtest_chat_text_has(p1, "Only P0 can unpause"), "the other player is told who can unpause")
	testing.expect_value(t, p1.pauses, pauses_before)

	// The pauser's !up resumes it; the resume is broadcast and the clock runs again.
	gtest_say(p0, "!up")
	gtest_pump(sv, live[:], 8)
	testing.expect(t, !server_paused(sv), "the pauser's !up resumes the deathmatch")
	testing.expect(t, !p1.pause.paused && p1.pause.by_slot == u8(p0.slot), "the resume message names the pauser")
	testing.expect(t, sv.pause_owner == nil, "the pause owner is cleared")
	after := sv.game.round.time_left
	gtest_pump(sv, live[:], 12)
	testing.expect(t, sv.game.round.time_left < after, "the deathmatch clock runs again")

	// One pause per player per round: P0 can't pause again on this map.
	pauses_before = p0.pauses
	gtest_say(p0, "!p")
	gtest_pump(sv, live[:], 8)
	testing.expect(t, !server_paused(sv), "a player may pause once per round")
	testing.expect(t, gtest_chat_text_has(p0, "already paused this round"), "the one-pause-per-player rule is told")
	testing.expect_value(t, p0.pauses, pauses_before)

	// A spectator can't pause.
	gtest_say(p3, "!p")
	gtest_pump(sv, live[:], 8)
	testing.expect(t, !server_paused(sv), "a spectator can't pause")
	testing.expect(t, gtest_chat_text_has(p3, "Spectators can't pause"), "the spectator is told why")

	// P1 (who hasn't paused yet) may pause.
	gtest_say(p1, "!p")
	gtest_pump(sv, live[:], 8)
	testing.expect(t, server_paused(sv), "another player may pause")
	owner, has_owner = sv.pause_owner.?
	testing.expect(t, has_owner && owner == p1.slot, "P1 owns the pause")

	// A player joining while paused is sent the current pause after its Map.
	p5 := new(GTest_Client)
	defer free(p5)
	testing.expect(t, gtest_open(p5, names[5], tokens[5], GATHER_TEST_PORT_8), "connect P5 while paused")
	defer if p5.link.host != nil do net.net_close(&p5.link)
	append(&live, p5)
	for _ in 0 ..< 120 {
		gtest_pump(sv, live[:], 1)
		if p5.welcomed && p5.has_pause do break
	}
	testing.expect(t, p5.welcomed, "P5 joined while paused")
	testing.expect(t, p5.has_pause && p5.pause.paused, "a player joining while paused is sent the pause")
	testing.expect(t, p5.pause.by_slot == u8(p1.slot) && utils.short_string_text(&p5.pause.by_name) == "P1", "and who owns it")
	gtest_say(p5, "!up")
	gtest_pump(sv, live[:], 8)
	testing.expect(t, server_paused(sv), "a late joiner can't unpause")

	// Admin /pause overrides the player's pause and clears its owner; the old pauser can no
	// longer !up, and the admin pause is told as PAUSE_NO_PLAYER.
	sv.players[p2.slot].admin = true
	gtest_say(p2, "/pause")
	gtest_pump(sv, live[:], 10)
	testing.expect(t, server_paused(sv), "the admin pause keeps the game paused")
	testing.expect(t, sv.pause_owner == nil, "the admin pause clears the player owner")
	testing.expect(t, p0.pause.paused && p0.pause.by_slot == u8(net.PAUSE_NO_PLAYER), "the admin pause is broadcast as PAUSE_NO_PLAYER")
	testing.expect_value(t, p0.pause.by_name.length, u8(0))
	gtest_say(p1, "!up")
	gtest_pump(sv, live[:], 8)
	testing.expect(t, server_paused(sv), "the old pauser can't unpause an admin's pause")
	testing.expect(t, gtest_chat_text_has(p1, "An admin paused the game"), "the old pauser is told an admin owns it")

	// Admin /unpause resumes it and broadcasts PAUSE_NO_PLAYER.
	gtest_say(p2, "/unpause")
	gtest_pump(sv, live[:], 10)
	testing.expect(t, !server_paused(sv), "the admin unpauses the game")
	testing.expect(t, !p0.pause.paused && p0.pause.by_slot == u8(net.PAUSE_NO_PLAYER), "the admin unpause is broadcast as PAUSE_NO_PLAYER")
	testing.expect(t, sv.pause_owner == nil, "no player owns the resumed game")

	// The pauser leaving auto-unpauses and broadcasts the resume.
	gtest_say(p2, "!p")
	gtest_pump(sv, live[:], 10)
	testing.expect(t, server_paused(sv), "P2 can pause as a player after the admin unpause")
	owner, has_owner = sv.pause_owner.?
	testing.expect(t, has_owner && owner == p2.slot, "P2 owns the pause")
	net.net_close(&p2.link)
	for _ in 0 ..< 120 {
		gtest_pump(sv, live[:], 1)
		if !server_paused(sv) do break
	}
	testing.expect(t, !server_paused(sv), "the pauser leaving unpauses the game")
	testing.expect(t, sv.pause_owner == nil, "the owner is cleared when the pauser leaves")
	testing.expect(t, gtest_chat_text_has(p0, "Game unpaused: P2 left."), "everyone hears why it resumed")
	testing.expect(t, !p0.pause.paused && p0.pause.by_slot == u8(net.PAUSE_NO_PLAYER), "the auto-unpause is broadcast")
}

// On a gather map: pause freezes the round and resumes; only the pauser may unpause; one
// pause per player per map, reset when the next map starts; a joiner while paused hears it;
// a spectator can't pause.
@(test)
gather_pause_map :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_pause_map_test")
	if !db_ok do return
	defer os.remove_all(dir)
	now := i64(time.to_unix_seconds(time.now()))
	names := [7]string{"M0", "M1", "M2", "M3", "M4", "M5", "Spec"}
	tokens := [7]string{"m0t", "m1t", "m2t", "m3t", "m4t", "m5t", "spt"}
	for i in 0 ..< 7 {
		testing.expectf(t, gtest_seed_account(&db, names[i], tokens[i], 1000, now) != 0, "seed %s", names[i])
	}
	gather_db_close(&db)

	config: res.Server_Config
	sv := gtest_start_gather(t, &config, GATHER_TEST_PORT_9, db_path)
	defer free(sv)
	defer server_destroy(sv)

	clients: [6]^GTest_Client
	live := make([dynamic]^GTest_Client)
	defer delete(live)
	for i in 0 ..< 6 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], GATHER_TEST_PORT_9), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	for c in clients do append(&live, c)
	testing.expect(t, gtest_clients_ready(sv, live[:], true), "six connected")

	// Six queue, Alpha votes map 1, and the gather map plays.
	for c in live do gtest_action(c, .Join_Queue, 0)
	for _ in 0 ..< 120 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.active && sv.gather.phase == .Vote do break
	}
	testing.expect(t, sv.gather.active && sv.gather.phase == .Vote, "the gather forms")
	for s in sv.gather.roster[:3] do gtest_action(gtest_find_client(live[:], s), .Vote, 0)
	gtest_pump(sv, live[:], 8)
	sv.gather.vote_deadline = sv.ticks
	for _ in 0 ..< 60 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.phase == .Playing do break
	}
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Playing)
	testing.expect(t, !server_paused(sv), "the gather map plays")
	m0, m1 := clients[0], clients[1]

	// A gather player's !p pauses the map and is broadcast to all six.
	gtest_say(m0, "!p")
	gtest_pump(sv, live[:], 8)
	testing.expect(t, server_paused(sv), "a gather player's !p pauses the map")
	owner, has_owner := sv.pause_owner.?
	testing.expect(t, has_owner && owner == m0.slot, "the gather player owns the pause")
	for c in live do testing.expectf(t, c.pause.paused && c.pause.by_slot == u8(m0.slot) && utils.short_string_text(&c.pause.by_name) == "M0", "%s received the pause", c.name)
	held := sv.game.round.time_left
	gtest_pump(sv, live[:], 25)
	testing.expect(t, server_paused(sv), "the gather map stays paused")
	testing.expect_value(t, sv.game.round.time_left, held)

	// A spectator joining while paused gets the current pause after its Map, and can't
	// pause or unpause.
	spec := new(GTest_Client)
	defer free(spec)
	testing.expect(t, gtest_open(spec, names[6], tokens[6], GATHER_TEST_PORT_9), "connect the spectator")
	defer if spec.link.host != nil do net.net_close(&spec.link)
	append(&live, spec)
	for _ in 0 ..< 120 {
		gtest_pump(sv, live[:], 1)
		if spec.welcomed && spec.has_pause do break
	}
	testing.expect(t, spec.welcomed, "the spectator joined the paused map")
	testing.expect(t, spec.has_pause && spec.pause.paused && spec.pause.by_slot == u8(m0.slot), "the joiner is sent the current pause after its Map")
	testing.expect_value(t, utils.short_string_text(&spec.pause.by_name), "M0")

	// Only the pauser may unpause.
	pauses_before := m1.pauses
	gtest_say(m1, "!up")
	gtest_say(spec, "!p")
	gtest_pump(sv, live[:], 8)
	testing.expect(t, server_paused(sv), "only the pauser can unpause the gather map")
	testing.expect(t, gtest_chat_text_has(m1, "Only M0 can unpause"), "the other player is told who can unpause")
	testing.expect(t, gtest_chat_text_has(spec, "Spectators can't pause"), "the spectator is told why they can't pause")
	testing.expect_value(t, m1.pauses, pauses_before)

	// The pauser's !up resumes it; the clock runs again.
	gtest_say(m0, "!up")
	gtest_pump(sv, live[:], 10)
	testing.expect(t, !server_paused(sv), "the pauser's !up resumes the gather map")
	testing.expect(t, !m1.pause.paused && m1.pause.by_slot == u8(m0.slot), "the resume is broadcast and names the pauser")
	after := sv.game.round.time_left
	gtest_pump(sv, live[:], 12)
	testing.expect(t, sv.game.round.time_left < after, "the gather clock runs again")

	// One pause per player per map: M0 can't pause again on map 1.
	pauses_before = m0.pauses
	gtest_say(m0, "!p")
	gtest_pump(sv, live[:], 8)
	testing.expect(t, !server_paused(sv), "a player may pause once per map")
	testing.expect(t, gtest_chat_text_has(m0, "already paused this round"), "the one-pause-per-player rule is told")
	testing.expect_value(t, m0.pauses, pauses_before)

	// Map 2: the map change resets everyone's once-per-round pause.
	sv.game.round.captures[.Alpha] = 10
	gtest_pump(sv, live[:], 8)
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Vote)
	for s in sv.gather.roster[3:] do gtest_action(gtest_find_client(live[:], s), .Vote, 1)
	gtest_pump(sv, live[:], 8)
	sv.gather.vote_deadline = sv.ticks
	for _ in 0 ..< 60 {
		gtest_pump(sv, live[:], 1)
		if sv.gather.phase == .Playing do break
	}
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Playing)
	for used, i in sv.pause_used {
		if used do testing.expectf(t, false, "slot %d's pause wasn't reset by the new map", i)
	}
	gtest_say(m0, "!p")
	gtest_pump(sv, live[:], 8)
	testing.expect(t, server_paused(sv), "the new map resets the one pause per player")
	owner, has_owner = sv.pause_owner.?
	testing.expect(t, has_owner && owner == m0.slot, "M0 owns the new map's pause")
	gtest_say(m0, "!up")
	gtest_pump(sv, live[:], 8)
	testing.expect(t, !server_paused(sv), "and unpauses it again")
}
