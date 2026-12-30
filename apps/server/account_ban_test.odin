package server

import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

import game "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"

ACCOUNT_BAN_TEST_PORT :: 40113

// An admin play-ban is enforced on both sides of a connection: a new Hello is refused
// with the reason, and a player already on the server is kicked by the shared-database
// poll shortly after the ban row is written.
@(test)
account_ban_refuses_and_kicks :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := gtest_temp_db(t, "soldatreloaded_account_ban_test")
	defer os.remove_all(dir)
	if !db_ok do return
	now := i64(time.to_unix_seconds(time.now()))
	pre_id := gtest_seed_account(&db, "PreBanned", "pre-banned-token", 1000, now)
	kicked_id := gtest_seed_account(&db, "Kicked", "kicked-token", 1000, now)
	testing.expect(t, pre_id != 0 && kicked_id != 0, "seed the two accounts")
	testing.expect(t, gdb_exec(db.conn, "UPDATE accounts SET banned_at = 1, ban_reason = 'Cheating' WHERE username = 'PreBanned';"), "ban the first account")
	gather_db_close(&db)

	config := res.DEFAULT_SERVER_CONFIG
	config.server.port = ACCOUNT_BAN_TEST_PORT
	config.server.hostname = "Account ban test"
	config.server.rcon = false
	config.lobby.public = false
	sv := new(Server)
	ok := server_init(sv, Options{
		config = &config, data_dir = game.DATA_DIR, first_map = "ctf_Guardian",
		weapons = res.GATHER_WEAPONS, gather = true, gather_db = db_path,
	})
	testing.expect(t, ok, "the gather server starts")
	if !ok do return
	defer free(sv)
	defer server_destroy(sv)

	// A banned account cannot join, token or not.
	pre := new(GTest_Client)
	defer free(pre)
	defer if pre.link.host != nil do net.net_close(&pre.link)
	testing.expect(t, gtest_open(pre, "PreBanned", "pre-banned-token", ACCOUNT_BAN_TEST_PORT))
	pre_live := make([]^GTest_Client, 1, context.temp_allocator)
	pre_live[0] = pre
	for _ in 0 ..< 180 {
		gtest_pump(sv, pre_live, 1)
		if pre.denied do break
	}
	testing.expect(t, pre.denied && !pre.welcomed, "a banned account is refused at join")
	testing.expect(t, strings.contains(utils.short_string_text(&pre.denial.reason), "banned from playing"), "the denial says the account is banned")
	testing.expect(t, strings.contains(utils.short_string_text(&pre.denial.reason), "Cheating"), "the denial includes the ban reason")

	// An account already connected is kicked when the admin panel writes the ban.
	c := new(GTest_Client)
	defer free(c)
	defer if c.link.host != nil do net.net_close(&c.link)
	testing.expect(t, gtest_open(c, "Kicked", "kicked-token", ACCOUNT_BAN_TEST_PORT))
	live := make([]^GTest_Client, 1, context.temp_allocator)
	live[0] = c
	for _ in 0 ..< 180 {
		gtest_pump(sv, live, 1)
		if c.welcomed && c.has_state do break
	}
	testing.expect(t, c.welcomed, "the unbanned account joins")
	testing.expect(t, gdb_exec(sv.gather.db.conn, "UPDATE accounts SET banned_at = 1, ban_reason = 'Abuse' WHERE username = 'Kicked';"), "ban the connected account")
	for _ in 0 ..< 300 {
		gtest_pump(sv, live, 1)
		if c.denied do break
	}
	testing.expect(t, c.denied, "the poll kicks the connected banned account")
	testing.expect(t, strings.contains(utils.short_string_text(&c.denial.reason), "banned from playing"), "the kick says why")
	testing.expect(t, strings.contains(utils.short_string_text(&c.denial.reason), "Abuse"), "the kick includes the ban reason")
}
