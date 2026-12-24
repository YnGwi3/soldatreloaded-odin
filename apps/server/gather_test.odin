package server

import sa "core:container/small_array"
import "core:c"
import "core:crypto/sha2"
import "core:os"
import "core:testing"
import "core:time"

import "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"

// A real-socket gather: six signed-in clients queue, the server balances them by MMR,
// Alpha votes map 1, Bravo votes map 2, all six vote map 3, and the match, map and
// player rows plus MMR changes are checked in the shared SQLite file.
//
//   odin test apps/server -define:ODIN_TEST_THREADS=1

GATHER_TEST_PORT :: 40033
GATHER_TEST_PORT_2 :: 40034
GATHER_TEST_PORT_3 :: 40035
GATHER_SCRIPT_MANAGED_PORT :: 40053
GATHER_TEST_TOKEN_MAX :: 64

// The tests read data/ and write no configs; they run from the repository's root and step
// into assets/ once. (No @(init): this package is imported by tests/server, whose own
// init enters assets, and a second chdir would fail.)
gather_test_enter_assets :: proc() {
	if os.exists("assets/data") {
		if os.change_directory("assets") != nil do panic("run the tests from the repository's root, where assets/ is")
	}
}

GTest_Client :: struct {
	link:        net.Link,
	protocol:    net.Protocol,
	token:       string,
	name:        string,
	slot:        game.Soldier_Id,
	welcomed:    bool,
	denied:      bool,
	denial:      net.Msg_Denied,
	has_state:   bool,
	state:       net.Msg_Gather_State,
	has_pool:    bool,
	pool:        net.Msg_Gather_Pool,
	has_summary: bool,
	summary:     net.Msg_Gather_Summary,
	has_pause:   bool,
	pause:       net.Msg_Pause,
	pauses:      int,
	has_party:   bool,
	party:       net.Msg_Gather_Party,
	parties:     int,
	has_redirect: bool,
	redirect:     net.Msg_Gather_Redirect,
	redirects:    int,
	has_ssm_state: bool,
	ssm_state:     net.Msg_SSM_State,
	ssm_states:    int,
	has_ssm_frame: bool,
	ssm_frame:     net.Msg_SSM_Frame,
	ssm_frames:    int,
	ssm_frame_log: sa.Small_Array(64, net.Msg_SSM_Frame),
	chat_lines:  sa.Small_Array(32, net.Msg_Chat),
	maps:        int,
	map_mode:    game.Game_Mode,
	map_limit:   u16,
	map_time_left: u32,
	map_rope:    bool,
	map_downroll: bool,
	queue_only:  bool, // JOIN PUBLIC GATHER's Hello: don't auto-enter the lobby deathmatch
	closed:      bool,
}

gtest_open :: proc(c: ^GTest_Client, name, token: string, port := u16(GATHER_TEST_PORT), protocol := net.Protocol.NMS) -> bool {
	c^ = {name = name, token = token, protocol = protocol}
	return net.net_connect_protocol(&c.link, "127.0.0.1", port, protocol)
}

gtest_send_hello :: proc(c: ^GTest_Client) {
	hello := net.Msg_Hello{
		version   = net.protocol_version(c.protocol),
		primary   = .AK74,
		secondary = .Knife,
		hwid      = utils.short_string(11, "0123456789A"),
		queue_only = c.queue_only,
	}
	utils.short_string_set(&hello.name, c.name)
	utils.short_string_set(&hello.token, c.token)
	net.protocol_send_message(c.protocol, c.protocol == .Mach, c.link.peer, .Hello, net.msg_hello, &hello)
}

gtest_pump_client :: proc(c: ^GTest_Client) {
	e: net.Event
	for c.link.host != nil && net.net_poll(&c.link, &e, 0) != .None {
		switch e.kind {
		case .None:
		case .Connect:
			gtest_send_hello(c)
		case .Disconnect:
			c.closed = true
		case .Message:
			data := e.data[:e.size]
			translated: [net.MTU]u8
			if c.protocol == .Mach {
				if e.msg == .Mach_Extension {
					inner := net.mach_unwrap_extension(data)
					if inner == nil do continue
					data = inner
				} else if e.msg == .Snapshot {
					continue
				} else {
					bytes := net.mach_to_nms_message(e.msg, data, translated[:])
					if bytes == nil do continue
					data = bytes
				}
			}
			b := net.buffer_reader(data)
			kind: net.Msg_Kind
			net.msg_kind(&b, &kind)
			#partial switch kind {
			case .Welcome:
				m: net.Msg_Welcome
				net.msg_welcome(&b, &m)
				c.slot = m.slot
				c.welcomed = true
			case .Denied:
				m: net.Msg_Denied
				net.msg_denied(&b, &m)
				c.denial = m
				c.denied = true
			case .Map:
				m: net.Msg_Map
				net.msg_map(&b, &m)
				c.maps += 1
				c.map_mode = m.mode
				c.map_limit = m.limit
				c.map_time_left = m.time_left
				c.map_rope = m.rope
				c.map_downroll = m.downroll
			case .Gather_Pool:
				m: net.Msg_Gather_Pool
				net.msg_gather_pool(&b, &m)
				c.pool = m
				c.has_pool = true
			case .Gather_State:
				m: net.Msg_Gather_State
				net.msg_gather_state(&b, &m)
				c.state = m
				c.has_state = true
			case .Gather_Summary:
				m: net.Msg_Gather_Summary
				net.msg_gather_summary(&b, &m)
				c.summary = m
				c.has_summary = true
			case .Chat:
				m: net.Msg_Chat
				net.msg_chat(&b, &m)
				sa.append(&c.chat_lines, m)
			case .Pause:
				m: net.Msg_Pause
				net.msg_pause(&b, &m)
				c.pause = m
				c.has_pause = true
				c.pauses += 1
			case .Gather_Party:
				m: net.Msg_Gather_Party
				net.msg_gather_party(&b, &m)
				c.party = m
				c.has_party = true
				c.parties += 1
			case .Gather_Redirect:
				m: net.Msg_Gather_Redirect
				net.msg_gather_redirect(&b, &m)
				c.redirect = m
				c.has_redirect = true
				c.redirects += 1
			case .SSM_State:
				m: net.Msg_SSM_State
				net.msg_ssm_state(&b, &m)
				c.ssm_state = m
				c.has_ssm_state = true
				c.ssm_states += 1
			case .SSM_Frame:
				m: net.Msg_SSM_Frame
				net.msg_ssm_frame(&b, &m)
				c.ssm_frame = m
				c.has_ssm_frame = true
				c.ssm_frames += 1
				sa.append(&c.ssm_frame_log, m)
			case .Weapons, .Snapshot, .Text, .Vote, .Map_Change, .Map_Art, .Map_Part, .Map_Reply:
			}
		}
	}
}

gtest_ssm_action :: proc(c: ^GTest_Client, action: net.SSM_Action_Kind, fighter: net.SSM_Fighter = .Ryu) {
	// The old tests name a legacy fighter; send the powers that fighter had, so those
	// moves keep testing the same specials. Custom-power tests use gtest_ssm_powers.
	gtest_ssm_powers(c, action, ssm_primary_power_of(fighter), ssm_secondary_power_of(fighter), fighter)
}

gtest_ssm_powers :: proc(c: ^GTest_Client, action: net.SSM_Action_Kind, primary: net.SSM_Primary_Power, secondary: net.SSM_Secondary_Power, fighter: net.SSM_Fighter = .Ryu) {
	m := net.Msg_SSM_Action{action = action, fighter = fighter, primary_power = primary, secondary_power = secondary}
	net.net_send_message(c.link.peer, .SSM_Action, net.msg_ssm_action, &m)
}

gtest_ssm_input :: proc(c: ^GTest_Client, dir: u8 = 0, buttons: u8 = 0, extra: u8 = 0) {
	m := net.Msg_SSM_Input{dir = dir, buttons = buttons, extra = extra}
	net.net_send_message(c.link.peer, .SSM_Input, net.msg_ssm_input, &m)
}

gtest_say :: proc(c: ^GTest_Client, text: string) {
	m := net.Msg_Chat{text = utils.short_string(128, text)}
	net.net_send_message(c.link.peer, .Chat, net.msg_chat, &m)
}

gtest_action :: proc(c: ^GTest_Client, action: net.Gather_Action, map_index: u8, target: u8 = 0) {
	m := net.Msg_Gather_Action{action = action, map_index = map_index, target = target}
	net.protocol_send_message(c.protocol, c.protocol == .Mach, c.link.peer, .Gather_Action, net.msg_gather_action, &m)
}

gtest_pump :: proc(sv: ^Server, clients: []^GTest_Client, ticks: int) {
	for _ in 0 ..< ticks {
		server_pump(sv, 1.0 / f64(game.TICK_RATE))
		for c in clients do gtest_pump_client(c)
		time.sleep(time.Millisecond)
	}
}

// Tests that are not about the 10-second map-start countdown run the hold out at once:
// the next server tick unpauses and broadcasts the end of the PAUSE_MAP_START hold.
gtest_skip_map_start :: proc(sv: ^Server, clients: []^GTest_Client) {
	if !sv.gather.map_start_hold do return
	sv.gather.map_start_deadline = sv.ticks
	for _ in 0 ..< 20 {
		gtest_pump(sv, clients, 1)
		if !sv.gather.map_start_hold && !server_paused(sv) do break
	}
}

gtest_seed_account :: proc(db: ^Gather_DB, username, token: string, mmr: i32, now: i64) -> i64 {
	stmt, prepared := gdb_prepare(db.conn, `
		INSERT INTO accounts (username, password_hash, created_at, mmr, mmr_mu, mmr_sigma)
		VALUES (?, 'x', ?, ?, ?, ?)`)
	if !prepared || stmt == nil do return 0
	ok := gdb_bind_text(stmt, 1, username) &&
		gdb_bind_i64(stmt, 2, now) &&
		gdb_bind_i64(stmt, 3, i64(mmr)) &&
		gdb_bind_f64(stmt, 4, trueskill_mu_from_mmr(mmr)) &&
		gdb_bind_f64(stmt, 5, TRUESKILL_SIGMA)
	if ok do _, ok = gdb_step(stmt)
	gdb_finalize(stmt)
	if !ok do return 0
	id := gdb_last_id(db.conn)
	hash: [32]u8
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)token)
	sha2.final(&ctx, hash[:])
	ins, prepared_ins := gdb_prepare(db.conn, `INSERT INTO sessions (token_hash, account_id, created_at, expires_at) VALUES (?, ?, ?, ?)`)
	if !prepared_ins || ins == nil do return 0
	ok = gdb_bind_blob(ins, 1, hash[:]) && gdb_bind_i64(ins, 2, id) && gdb_bind_i64(ins, 3, now) && gdb_bind_i64(ins, 4, now + 3600)
	if ok do _, ok = gdb_step(ins)
	gdb_finalize(ins)
	return id if ok else 0
}

gtest_scalar :: proc(db: ^Gather_DB, sql: string, args: []i64) -> (value: i64, text: string, ok: bool) {
	stmt, prepared := gdb_prepare(db.conn, sql)
	if !prepared || stmt == nil do return
	defer gdb_finalize(stmt)
	for arg, i in args {
		if !gdb_bind_i64(stmt, c.int(i + 1), arg) do return
	}
	row, good := gdb_step(stmt)
	if !good || !row do return
	return gdb_col_i64(stmt, 0), gdb_col_text(stmt, 0), true
}

gtest_find_client :: proc(clients: []^GTest_Client, slot: game.Soldier_Id) -> ^GTest_Client {
	for c in clients do if c.slot == slot do return c
	return nil
}

@(test)
gather_flow :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	temp, temp_err := os.temp_directory(context.temp_allocator)
	testing.expectf(t, temp_err == nil, "temp directory: %v", temp_err)
	dir := utils.temp_path(temp, "soldatreloaded_gather_test")
	os.remove_all(dir)
	os.make_directory_all(dir)
	defer os.remove_all(dir)
	db_path := utils.temp_path(dir, "gather.db")
	now := i64(time.to_unix_seconds(time.now()))
	db, db_ok := gather_db_open(db_path)
	testing.expect(t, db_ok)
	mmrs := [6]i32{1000, 1020, 1040, 1060, 1080, 1100}
	names := [6]string{"AlphaOne", "BravoOne", "AlphaTwo", "BravoTwo", "AlphaThree", "BravoThree"}
	tokens := [6]string{"token-one", "token-two", "token-three", "token-four", "token-five", "token-six"}
	for i in 0 ..< 6 {
		testing.expectf(t, gtest_seed_account(&db, names[i], tokens[i], mmrs[i], now) != 0, "seed %s", names[i])
	}
	gather_db_close(&db)

	config: res.Server_Config = res.DEFAULT_SERVER_CONFIG
	config.server.port = GATHER_TEST_PORT
	config.server.hostname = "Gather test"
	config.server.rcon = false
	config.lobby.public = false
	sv := new(Server)
	defer free(sv)
	opts := Options{
		config    = &config,
		data_dir  = game.DATA_DIR,
		first_map = "ctf_Guardian",
		weapons   = res.GATHER_WEAPONS,
		gather    = true,
		gather_db = db_path,
	}
	testing.expect(t, server_init(sv, opts))
	defer server_destroy(sv)
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Idle)
	testing.expect_value(t, sv.gather.map_count, net.GATHER_POOL_MAX)
	testing.expect(t, server_paused(sv), "the idle round is paused")

	// A guest without a token is refused, and the connection closes.
	guest := new(GTest_Client)
	defer free(guest)
	testing.expect(t, gtest_open(guest, "Guest", ""))
	defer if guest.link.host != nil do net.net_close(&guest.link)
	gtest_pump(sv, nil, 1)
	for _ in 0 ..< 120 {
		gtest_pump(sv, nil, 1)
		gtest_pump_client(guest)
		if guest.denied do break
	}
	testing.expect(t, guest.denied, "a gather server refuses a guest")
	testing.expect(t, !guest.welcomed, "the guest never got a slot")

	clients: [6]^GTest_Client
	// The first gather test uses the first port.
	for i in 0 ..< 6 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i]), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([]^GTest_Client, len(clients), context.temp_allocator)
	copy(live, clients[:])
	for _ in 0 ..< 180 {
		done := true
		for c in clients do done = done && c.welcomed && c.has_state && c.has_pool
		if done do break
		gtest_pump(sv, live, 1)
	}
	for c in clients {
		testing.expectf(t, c.welcomed, "%s was welcomed", c.name)
		testing.expectf(t, c.has_pool && c.pool.count == net.GATHER_POOL_MAX, "%s got the fifteen-map pool", c.name)
		testing.expectf(t, c.has_state && c.state.phase == .Idle, "%s got the idle state", c.name)
	}

	// All six queue: the gather forms immediately, with the best-balanced MMR split.
	for c in clients do gtest_action(c, .Join_Queue, 0)
	for _ in 0 ..< 120 {
		gtest_pump(sv, live, 1)
		if sv.gather.active && sv.gather.phase == .Vote do break
	}
	testing.expect(t, sv.gather.active, "the sixth queue join starts the gather")
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Vote)
	testing.expect_value(t, sv.gather.roster_count, 6)
	alpha_slots := sv.gather.roster[:3]
	bravo_slots := sv.gather.roster[3:]
	alpha_sum, bravo_sum: i32
	for s in alpha_slots do alpha_sum += sv.players[s].mmr
	for s in bravo_slots do bravo_sum += sv.players[s].mmr
	diff := alpha_sum - bravo_sum
	if diff < 0 do diff = -diff
	testing.expect_value(t, diff, i32(20)) // the optimal split of 1000..1100
	testing.expect_value(t, len(alpha_slots), 3)
	testing.expect_value(t, sv.gather.vote_team, net.Gather_Side.Alpha)
	testing.expect_value(t, sv.gather.vote_candidates, u16((1 << net.GATHER_POOL_MAX) - 1))

	// Only the voting team may vote; Alpha's three all choose newLava (fixed pool index 4).
	bravo_client := gtest_find_client(live, bravo_slots[0])
	gtest_action(bravo_client, .Vote, u8(net.GATHER_POOL_MAX)) // ignored: not Bravo's turn
	gtest_pump(sv, live, 6)
	testing.expect_value(t, sv.gather.votes[bravo_slots[0]], u8(0))
	for s in alpha_slots {
		c := gtest_find_client(live, s)
		gtest_action(c, .Vote, 4)
	}
	for _ in 0 ..< 60 {
		gtest_pump(sv, live, 1)
		if sv.gather.phase == .Playing do break
	}
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Playing)
	gtest_skip_map_start(sv, live)
	testing.expect_value(t, utils.short_string_text(&sv.gather.map_names[0]), "ctf_newLava")
	testing.expect_value(t, sv.gather.map_number, 1)
	testing.expect_value(t, sv.gather.map_picks[0], net.Gather_Side.Alpha)

	// Inject one tick of events for AlphaOne (roster slot 0), its teammate AlphaTwo (slot
	// 1) and BravoOne (slot 3), so the per-player map stats have something to write.
	// AlphaTwo damages BravoOne before AlphaOne finishes him: AlphaTwo gets the assist.
	alpha0, alpha1, bravo0 := alpha_slots[0], alpha_slots[1], bravo_slots[0]
	sa.clear(&sv.game.output.events)
	sa.clear(&sv.game.output.rulings)
	sa.push_back(&sv.game.output.events, game.Fired{soldier = alpha0, weapon = .AK74})
	sa.push_back(&sv.game.output.events, game.Flag_Drop{soldier = bravo0})
	sa.push_back(&sv.game.output.rulings, game.Damage{attacker = alpha1, target = bravo0, weapon = .AK74, amount = 40, part = 1, health_before = 100})
	sa.push_back(&sv.game.output.rulings, game.Damage{attacker = alpha0, target = bravo0, weapon = .AK74, amount = 70, part = GATHER_HEAD_PART, health_before = 100})
	sa.push_back(&sv.game.output.rulings, game.Kill{killer = alpha0, target = bravo0, weapon = .AK74, part = 0})
	sa.push_back(&sv.game.output.rulings, game.Flag_Grab{soldier = alpha0})
	sa.push_back(&sv.game.output.rulings, game.Flag_Capture{soldier = alpha0})
	sa.push_back(&sv.game.output.rulings, game.Flag_Return{returner = alpha0})
	gather_observe_tick(sv)
	testing.expect_value(t, sv.gather.stats[alpha0].kills, i64(1))
	testing.expect_value(t, sv.gather.stats[alpha0].assists, i64(0))
	testing.expect_value(t, sv.gather.stats[alpha0].damage_dealt, f64(70))
	testing.expect_value(t, sv.gather.stats[alpha0].headshots, i64(1))
	testing.expect_value(t, sv.gather.stats[alpha0].captures, i64(1))
	testing.expect_value(t, sv.gather.stats[alpha1].assists, i64(1))
	testing.expect_value(t, sv.gather.stats[alpha1].damage_dealt, f64(40))
	testing.expect_value(t, sv.gather.stats[bravo0].deaths, i64(1))
	testing.expect_value(t, sv.gather.stats[bravo0].damage_taken, f64(110))
	testing.expect_value(t, sv.gather.stats[bravo0].drops, i64(1))

	// Alpha takes map 1 at the capture limit. Bravo's vote for map 2 opens.
	sv.game.round.captures[.Alpha] = 10
	gtest_pump(sv, live, 8)
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Vote)
	testing.expect_value(t, sv.gather.vote_team, net.Gather_Side.Bravo)
	testing.expect_value(t, sv.gather.map_results[0], net.Gather_Side.Alpha)
	// The per-weapon rows for map 1 were written with the map stats.
	weapon_rows, _, weapon_rows_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM gather_weapon_stats", nil)
	testing.expect(t, weapon_rows_ok)
	testing.expect_value(t, weapon_rows, i64(2))
	weapon_kills, _, weapon_kills_ok := gtest_scalar(&sv.gather.db, "SELECT kills FROM gather_weapon_stats WHERE account_id = ? AND weapon = 'AK-74'", {sv.players[alpha0].account_id})
	testing.expect(t, weapon_kills_ok)
	testing.expect_value(t, weapon_kills, i64(1))
	weapon_shots, _, weapon_shots_ok := gtest_scalar(&sv.gather.db, "SELECT shots_fired FROM gather_weapon_stats WHERE account_id = ? AND weapon = 'AK-74'", {sv.players[alpha0].account_id})
	testing.expect(t, weapon_shots_ok)
	testing.expect_value(t, weapon_shots, i64(1))
	weapon_hits, _, weapon_hits_ok := gtest_scalar(&sv.gather.db, "SELECT shots_hit FROM gather_weapon_stats WHERE account_id = ? AND weapon = 'AK-74'", {sv.players[alpha0].account_id})
	testing.expect(t, weapon_hits_ok)
	testing.expect_value(t, weapon_hits, i64(1))
	testing.expect_value(t, sv.gather.vote_candidates & (u16(1) << 4), u16(0)) // newLava is out
	testing.expect_value(t, sv.gather.vote_candidates & (u16(1) << 3), u16(1 << 3))

	// Bravo picks pool index 3 (the fixed Wretch). Alpha's votes are ignored this time.
	for s in alpha_slots do gtest_action(gtest_find_client(live, s), .Vote, 1)
	gtest_pump(sv, live, 6)
	testing.expect_value(t, sv.gather.votes[alpha0], u8(0))
	for s in bravo_slots do gtest_action(gtest_find_client(live, s), .Vote, 3)
	for _ in 0 ..< 60 {
		gtest_pump(sv, live, 1)
		if sv.gather.phase == .Playing do break
	}
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Playing)
	gtest_skip_map_start(sv, live)
	testing.expect_value(t, utils.short_string_text(&sv.gather.map_names[1]), "ctf_Wretch")
	testing.expect_value(t, sv.gather.map_number, 2)

	// One more tick of events on map 2, for the other side, so the stats screen's totals
	// have to add both maps together.
	sa.clear(&sv.game.output.events)
	sa.clear(&sv.game.output.rulings)
	sa.push_back(&sv.game.output.events, game.Fired{soldier = bravo0, weapon = .AK74})
	sa.push_back(&sv.game.output.rulings, game.Damage{attacker = bravo0, target = alpha0, weapon = .AK74, amount = 40, part = 2, health_before = 100})
	sa.push_back(&sv.game.output.rulings, game.Kill{killer = bravo0, target = alpha0, weapon = .AK74, part = 0})
	gather_observe_tick(sv)
	testing.expect_value(t, sv.gather.stats[bravo0].kills, i64(1))
	testing.expect_value(t, sv.gather.stats[alpha0].deaths, i64(1))

	// Bravo takes map 2. At 1-1 all six vote on map 3 from the pool, without maps 1 and 2.
	sv.game.round.captures[.Bravo] = 10
	gtest_pump(sv, live, 8)
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Vote)
	testing.expect_value(t, sv.gather.alpha_wins, 1)
	testing.expect_value(t, sv.gather.bravo_wins, 1)
	testing.expect_value(t, sv.gather.vote_all, true)
	testing.expect_value(t, sv.gather.picking_map, 3)
	testing.expect_value(t, sv.gather.vote_candidates & (u16(1) << 3), u16(0))
	testing.expect_value(t, sv.gather.vote_candidates & (u16(1) << 4), u16(0))
	candidate_count := 0
	for i in 0 ..< net.GATHER_POOL_MAX do if sv.gather.vote_candidates & (u16(1) << uint(i)) != 0 do candidate_count += 1
	testing.expect_value(t, candidate_count, net.GATHER_POOL_MAX - 2)
	// Older clients check vote_team == my_team; the all-six state still gives each player
	// their own side so they can vote.
	for c in live {
		testing.expect_value(t, c.state.phase, net.Gather_Phase.Vote)
		testing.expect_value(t, c.state.vote_team, c.state.my_team)
	}
	for s in sv.gather.roster {
		gtest_action(gtest_find_client(live, s), .Vote, 5)
	}
	for _ in 0 ..< 60 {
		gtest_pump(sv, live, 1)
		if sv.gather.phase == .Playing do break
	}
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Playing)
	gtest_skip_map_start(sv, live)
	testing.expect_value(t, sv.gather.map_number, 3)
	testing.expect_value(t, utils.short_string_text(&sv.gather.map_names[2]), "ctf_Mint")
	testing.expect_value(t, sv.gather.map_decider[2], false)
	testing.expect_value(t, sv.gather.map_picks[2], net.Gather_Side.None)

	// Alpha takes map 3; the series and the six accounts are written.
	sv.game.round.captures[.Alpha] = 10
	gtest_pump(sv, live, 8)
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Honour)
	testing.expect_value(t, sv.gather.final_winner, net.Gather_Side.Alpha)
	testing.expect_value(t, sv.gather.alpha_wins, 2)
	testing.expect_value(t, sv.gather.bravo_wins, 1)

	match_id := sv.gather.match_id
	status, status_text, status_ok := gtest_scalar(&sv.gather.db, "SELECT status FROM matches WHERE id = ?", {match_id})
	testing.expect(t, status_ok)
	testing.expect_value(t, status_text, "completed")
	_ = status
	winner, winner_text, winner_ok := gtest_scalar(&sv.gather.db, "SELECT winner_team FROM matches WHERE id = ?", {match_id})
	testing.expect(t, winner_ok)
	testing.expect_value(t, winner_text, "alpha")
	_ = winner
	maps_played, _, maps_ok := gtest_scalar(&sv.gather.db, "SELECT maps_played FROM matches WHERE id = ?", {match_id})
	testing.expect(t, maps_ok)
	testing.expect_value(t, maps_played, i64(3))
	maps, _, maps_rows := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM match_maps WHERE match_id = ?", {match_id})
	testing.expect(t, maps_rows)
	testing.expect_value(t, maps, i64(3))
	players, _, players_rows := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM match_players WHERE match_id = ?", {match_id})
	testing.expect(t, players_rows)
	testing.expect_value(t, players, i64(6))
	stats_rows, _, stats_rows_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM player_map_stats WHERE match_id = ?", {match_id})
	testing.expect(t, stats_rows_ok)
	testing.expect_value(t, stats_rows, i64(18))

	event_rows, _, event_rows_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM match_map_events WHERE match_id = ? AND map_number = 1", {match_id})
	testing.expect(t, event_rows_ok)
	testing.expect_value(t, event_rows, i64(6))
	kill_events, _, kill_events_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM match_map_events WHERE match_id = ? AND map_number = 1 AND kind = 'kill'", {match_id})
	testing.expect(t, kill_events_ok)
	testing.expect_value(t, kill_events, i64(2)) // the kill and the assisting teammate

	alpha0_account := sv.players[alpha0].account_id
	kills, _, kills_ok := gtest_scalar(&sv.gather.db, `
		SELECT kills FROM player_map_stats
		WHERE match_id = ? AND map_number = 1 AND account_id = ?`, {match_id, alpha0_account})
	testing.expect(t, kills_ok)
	testing.expect_value(t, kills, i64(1))
	headshots, _, headshots_ok := gtest_scalar(&sv.gather.db, `
		SELECT headshots FROM player_map_stats
		WHERE match_id = ? AND map_number = 1 AND account_id = ?`, {match_id, alpha0_account})
	testing.expect(t, headshots_ok)
	testing.expect_value(t, headshots, i64(1))
	damage, _, damage_ok := gtest_scalar(&sv.gather.db, `
		SELECT damage_dealt FROM player_map_stats
		WHERE match_id = ? AND map_number = 1 AND account_id = ?`, {match_id, alpha0_account})
	testing.expect(t, damage_ok)
	testing.expect_value(t, damage, i64(70))
	alpha0_before := mmrs[0]
	alpha0_after, _, alpha0_after_ok := gtest_scalar(&sv.gather.db, "SELECT mmr FROM accounts WHERE id = ?", {alpha0_account})
	testing.expect(t, alpha0_after_ok)
	testing.expect(t, alpha0_after > i64(alpha0_before), "the winning account gained MMR")
	bravo0_account := sv.players[bravo0].account_id
	bravo0_after, _, bravo0_after_ok := gtest_scalar(&sv.gather.db, "SELECT mmr FROM accounts WHERE id = ?", {bravo0_account})
	testing.expect(t, bravo0_after_ok)
	testing.expect(t, bravo0_after < i64(mmrs[3]), "the losing account lost MMR")
	alpha0_mu_up, _, alpha0_mu_ok := gtest_scalar(&sv.gather.db, "SELECT mmr_mu > 25.0 FROM accounts WHERE id = ?", {alpha0_account})
	testing.expect(t, alpha0_mu_ok)
	testing.expect_value(t, alpha0_mu_up, i64(1))
	alpha0_sigma_down, _, alpha0_sigma_ok := gtest_scalar(&sv.gather.db, "SELECT mmr_sigma < 8.333333333333334 FROM accounts WHERE id = ?", {alpha0_account})
	testing.expect(t, alpha0_sigma_ok)
	testing.expect_value(t, alpha0_sigma_down, i64(1))
	alpha1_account := sv.players[alpha1].account_id
	stored_assists, _, stored_assists_ok := gtest_scalar(&sv.gather.db, `
		SELECT assists FROM player_map_stats
		WHERE match_id = ? AND map_number = 1 AND account_id = ?`, {match_id, alpha1_account})
	testing.expect(t, stored_assists_ok)
	testing.expect_value(t, stored_assists, i64(1))
	rated, _, rated_ok := gtest_scalar(&sv.gather.db, `
		SELECT COUNT(*) FROM match_players
		WHERE match_id = ? AND mmr_after IS NOT NULL`, {match_id})
	testing.expect(t, rated_ok)
	testing.expect_value(t, rated, i64(6))

	// Honour after the series: each of the six can honour one and dishonour one of the
	// other five. The five are shown by the client; here the server takes picks from both
	// teams, clears the opposite pick when it names the same target, and only opens the
	// stats screen once the last player is ready.
	roster := sv.gather.roster
	c0 := gtest_find_client(live, roster[0])
	honour_next := u8(roster[1])
	dishonour_prev := u8(roster[5])
	gtest_action(c0, .Honour, 0, honour_next)
	gtest_pump(sv, live, 8)
	testing.expect_value(t, c0.state.honour_pick, honour_next)
	gtest_action(c0, .Dishonour, 0, honour_next)
	gtest_pump(sv, live, 8)
	testing.expect_value(t, c0.state.honour_pick, u8(net.GATHER_HONOUR_NONE))
	testing.expect_value(t, c0.state.dishonour_pick, honour_next)
	gtest_action(c0, .Honour, 0, honour_next)
	gtest_pump(sv, live, 8)
	testing.expect_value(t, c0.state.honour_pick, honour_next)
	testing.expect_value(t, c0.state.dishonour_pick, u8(net.GATHER_HONOUR_NONE))
	gtest_action(c0, .Dishonour, 0, dishonour_prev)
	gtest_pump(sv, live, 8)
	testing.expect_value(t, c0.state.honour_pick, honour_next)
	testing.expect_value(t, c0.state.dishonour_pick, dishonour_prev)
	testing.expect_value(t, c0.state.honour_ready_count, u8(0))
	for i in 1 ..< 6 {
		c := gtest_find_client(live, roster[i])
		gtest_action(c, .Honour, 0, u8(roster[(i + 1) % 6]))
		gtest_action(c, .Dishonour, 0, u8(roster[(i + 5) % 6]))
	}
	gtest_pump(sv, live, 12)
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Results)
	for c in clients do testing.expectf(t, c.has_summary, "%s received the stats summary", c.name)
	honour_rows, _, honour_rows_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM gather_honours WHERE match_id = ?", {match_id})
	testing.expect(t, honour_rows_ok)
	testing.expect_value(t, honour_rows, i64(12))
	for s in roster {
		account := sv.players[s].account_id
		h, _, h_ok := gtest_scalar(&sv.gather.db, `
			SELECT COUNT(*) FROM gather_honours
			WHERE match_id = ? AND target_account_id = ? AND kind = 'honour'`, {match_id, account})
		d, _, d_ok := gtest_scalar(&sv.gather.db, `
			SELECT COUNT(*) FROM gather_honours
			WHERE match_id = ? AND target_account_id = ? AND kind = 'dishonour'`, {match_id, account})
		testing.expect(t, h_ok && d_ok)
		testing.expect_value(t, h, i64(1))
		testing.expect_value(t, d, i64(1))
	}

	summary := c0.summary
	testing.expect_value(t, summary.count, u8(6))
	found_alpha0, found_alpha1, found_bravo0 := false, false, false
	for i in 0 ..< int(summary.count) {
		e := summary.players[i]
		testing.expect_value(t, e.honour, u8(1))
		testing.expect_value(t, e.dishonour, u8(1))
		testing.expectf(t, e.rounds > 0, "summary entry %d has counted rounds", i)
		testing.expectf(t, e.rating > 0, "summary entry %d has a soldat-stats-web rating", i)
		if e.slot == u8(alpha0) {
			found_alpha0 = true
			testing.expect_value(t, e.kills, u32(1))
			testing.expect_value(t, e.deaths, u32(1))
			testing.expect_value(t, e.assists, u32(0))
			testing.expect_value(t, e.damage_dealt, u32(70))
			testing.expect_value(t, e.damage_taken, u32(40))
			testing.expect_value(t, e.captures, u32(1))
			testing.expect_value(t, e.flag_grabs, u32(1))
			testing.expect_value(t, e.flag_returns, u32(1))
			testing.expect_value(t, e.headshots, u32(1))
			testing.expect_value(t, e.shots_fired, u32(1))
		}
		if e.slot == u8(alpha1) {
			found_alpha1 = true
			testing.expect_value(t, e.assists, u32(1))
			testing.expect_value(t, e.kills, u32(0))
			testing.expect_value(t, e.deaths, u32(0))
			testing.expect_value(t, e.damage_dealt, u32(40))
			testing.expect_value(t, e.damage_taken, u32(0))
		}
		if e.slot == u8(bravo0) {
			found_bravo0 = true
			testing.expect_value(t, e.kills, u32(1))
			testing.expect_value(t, e.deaths, u32(1))
			testing.expect_value(t, e.assists, u32(0))
			testing.expect_value(t, e.damage_dealt, u32(40))
			testing.expect_value(t, e.damage_taken, u32(110))
			testing.expect_value(t, e.flag_drops, u32(1))
			testing.expect_value(t, e.shots_fired, u32(1))
		}
	}
	testing.expect(t, found_alpha0 && found_alpha1 && found_bravo0, "the summary covers the series' recorded stats")
	// AlphaOne's kill, capture, grab, return and damage beat AlphaTwo's assist; the MVP is
	// the server's pick and travels in the summary every client got.
	testing.expect_value(t, summary.mvp_slot, u8(alpha0))
	for c in clients do testing.expectf(t, c.summary.mvp_slot == u8(alpha0), "%s received the MVP slot", c.name)

	// After the results have stood, the gather server returns to an open queue.
	sv.gather.deadline = sv.ticks
	gtest_pump(sv, live, 8)
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Idle)
	testing.expect(t, !sv.gather.active)
	// Returning to idle resets the queue to an empty open one.
	testing.expect_value(t, sv.gather.queue_kind, net.Gather_Queue_Kind.Open)
	testing.expect_value(t, sv.gather.queue_clan.length, u8(0))
	for c in clients {
		by_slot := sv.players[c.slot]
		testing.expect_value(t, by_slot.team, res.Team.Spectator)
		testing.expect(t, !by_slot.gather_in_match)
	}
	// The queue works again.
	gtest_action(clients[0], .Join_Queue, 0)
	gtest_pump(sv, live, 12)
	testing.expect_value(t, sv.gather.queue_count, 1)
	testing.expect(t, sv.players[clients[0].slot].gather_queued)
	testing.expect_value(t, clients[0].state.queue_kind, net.Gather_Queue_Kind.Open)
	testing.expect_value(t, utils.short_string_text(&clients[0].state.queue_host), "AlphaOne")
}

// A 2-0 ends the series after two maps. The next gather survives a player disconnect
// (2v3), the same account reclaims its seat, an outsider cannot join it, and !cancel
// from a majority of each team (two of three) cancels it without touching MMR.
@(test)
gather_two_zero_reconnect_and_cancel :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	temp, temp_err := os.temp_directory(context.temp_allocator)
	testing.expectf(t, temp_err == nil, "temp directory: %v", temp_err)
	dir := utils.temp_path(temp, "soldatreloaded_gather_test2")
	os.remove_all(dir)
	os.make_directory_all(dir)
	defer os.remove_all(dir)
	db_path := utils.temp_path(dir, "gather.db")
	now := i64(time.to_unix_seconds(time.now()))
	db, db_ok := gather_db_open(db_path)
	testing.expect(t, db_ok)
	names := [6]string{"P1", "P2", "P3", "P4", "P5", "P6"}
	tokens := [6]string{"t1", "t2", "t3", "t4", "t5", "t6"}
	ids: [6]i64
	for i in 0 ..< 6 {
		ids[i] = gtest_seed_account(&db, names[i], tokens[i], 1000, now)
		testing.expectf(t, ids[i] != 0, "seed %s", names[i])
	}
	extra_id := gtest_seed_account(&db, "Extra", "extra", 1000, now)
	testing.expect(t, extra_id != 0, "seed an outsider account")
	gather_db_close(&db)

	config: res.Server_Config = res.DEFAULT_SERVER_CONFIG
	config.server.port = GATHER_TEST_PORT_2
	config.server.hostname = "Gather test 2"
	config.server.rcon = false
	config.lobby.public = false
	sv := new(Server)
	defer free(sv)
	testing.expect(t, server_init(sv, Options{
		config = &config, data_dir = game.DATA_DIR, first_map = "ctf_Guardian",
		weapons = res.GATHER_WEAPONS, gather = true, gather_db = db_path,
	}))
	defer server_destroy(sv)

	clients: [6]^GTest_Client
	for i in 0 ..< 6 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], GATHER_TEST_PORT_2), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([]^GTest_Client, len(clients), context.temp_allocator)
	copy(live, clients[:])
	for _ in 0 ..< 180 {
		ready := true
		for c in clients do ready = ready && c.welcomed && c.has_state
		if ready do break
		gtest_pump(sv, live, 1)
	}
	for c in clients do testing.expectf(t, c.welcomed && c.has_state, "%s connected and got the gather state", c.name)

	queue_and_start_vote :: proc(t: ^testing.T, sv: ^Server, live: []^GTest_Client) {
		for c in live do gtest_action(c, .Join_Queue, 0)
		for _ in 0 ..< 120 {
			gtest_pump(sv, live, 1)
			if sv.gather.active && sv.gather.phase == .Vote do break
		}
		testing.expect(t, sv.gather.active && sv.gather.phase == .Vote, "the gather forms")
		for s in sv.gather.roster[:3] {
			gtest_action(gtest_find_client(live, s), .Vote, 0)
		}
		gtest_pump(sv, live, 6)
		sv.gather.vote_deadline = sv.ticks
		gtest_pump(sv, live, 8)
		testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Playing)
		gtest_skip_map_start(sv, live)
	}

	// Map 1, then Bravo's pick for map 2; Alpha wins both and the series ends 2-0.
	queue_and_start_vote(t, sv, live)
	sv.game.round.captures[.Alpha] = 10
	gtest_pump(sv, live, 8)
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Vote)
	testing.expect_value(t, sv.gather.vote_team, net.Gather_Side.Bravo)
	for s in sv.gather.roster[3:] {
		gtest_action(gtest_find_client(live, s), .Vote, 1)
	}
	gtest_pump(sv, live, 6)
	sv.gather.vote_deadline = sv.ticks
	gtest_pump(sv, live, 8)
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Playing)
	gtest_skip_map_start(sv, live)
	testing.expect_value(t, utils.short_string_text(&sv.gather.map_names[1]), "ctf_Rotten")
	sv.game.round.captures[.Alpha] = 10
	gtest_pump(sv, live, 8)
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Honour)
	testing.expect_value(t, sv.gather.alpha_wins, 2)
	testing.expect_value(t, sv.gather.maps_played, 2)
	testing.expect_value(t, sv.gather.map_names[2].length, u8(0))
	first_match := sv.gather.match_id
	played, _, played_ok := gtest_scalar(&sv.gather.db, "SELECT maps_played FROM matches WHERE id = ? AND status = 'completed'", {first_match})
	testing.expect(t, played_ok)
	testing.expect_value(t, played, i64(2))

	// The next gather: five stay, one disconnects on its first map. It is voided.
	sv.gather.deadline = sv.ticks
	gtest_pump(sv, live, 8)
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Results)
	for c in clients do testing.expectf(t, c.has_summary, "%s received the stats summary", c.name)
	zero_honours, _, zero_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM gather_honours WHERE match_id = ?", {first_match})
	testing.expect(t, zero_ok)
	testing.expect_value(t, zero_honours, i64(0))
	for i in 0 ..< int(clients[0].summary.count) {
		e := clients[0].summary.players[i]
		testing.expect_value(t, e.honour, u8(0))
		testing.expect_value(t, e.dishonour, u8(0))
	}
	sv.gather.deadline = sv.ticks
	gtest_pump(sv, live, 8)
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Idle)
	mmr_before_abort, _, mmr_before_ok := gtest_scalar(&sv.gather.db, "SELECT mmr FROM accounts WHERE id = ?", {ids[0]})
	testing.expect(t, mmr_before_ok)
	queue_and_start_vote(t, sv, live)
	second_match := sv.gather.match_id
	leaver_slot := sv.gather.roster[3]
	leaver := gtest_find_client(live, leaver_slot)
	net.net_close(&leaver.link)
	for _ in 0 ..< 240 {
		gtest_pump(sv, live, 1)
		if sv.players[leaver_slot].reserved do break
	}
	testing.expect(t, sv.gather.active && sv.gather.phase == net.Gather_Phase.Playing, "the gather keeps playing 2v3")
	testing.expect(t, sv.players[leaver_slot].reserved && !sv.players[leaver_slot].joined, "the leaver's seat is reserved")
	status, status_text, status_ok := gtest_scalar(&sv.gather.db, "SELECT status FROM matches WHERE id = ?", {second_match})
	testing.expect(t, status_ok)
	testing.expect_value(t, status_text, "live")
	_ = status

	// The same account reconnects and reclaims its seat and team.
	back := new(GTest_Client)
	defer free(back)
	testing.expect(t, gtest_open(back, leaver.name, leaver.token, GATHER_TEST_PORT_2))
	defer if back.link.host != nil do net.net_close(&back.link)
	for i in 0 ..< len(live) {
		if live[i] == leaver {
			live[i] = back
			break
		}
	}
	for _ in 0 ..< 240 {
		gtest_pump(sv, live, 1)
		if back.welcomed && back.has_state do break
	}
	testing.expect(t, back.welcomed && back.has_state, "the returning account connects")
	testing.expect_value(t, back.slot, leaver_slot)
	testing.expect(t, sv.players[leaver_slot].joined && !sv.players[leaver_slot].reserved, "the seat is reclaimed")
	testing.expect_value(t, back.state.my_team, net.Gather_Side.Bravo)
	testing.expect(t, sv.gather.active && sv.gather.match_id == second_match, "the same gather continues")

	// An outsider may connect but cannot join the running gather's queue.
	extra := new(GTest_Client)
	defer free(extra)
	testing.expect(t, gtest_open(extra, "Extra", "extra", GATHER_TEST_PORT_2))
	defer if extra.link.host != nil do net.net_close(&extra.link)
	all := make([]^GTest_Client, 7, context.temp_allocator)
	copy(all, live)
	all[6] = extra
	for _ in 0 ..< 240 {
		gtest_pump(sv, all, 1)
		if extra.welcomed && extra.has_state do break
	}
	testing.expect(t, extra.welcomed && extra.has_state, "the outsider connects")
	gtest_action(extra, .Join_Queue, 0)
	gtest_pump(sv, all, 8)
	testing.expect(t, !sv.players[extra.slot].gather_queued && !sv.players[extra.slot].gather_in_match, "the outsider cannot join the active gather")
	testing.expect_value(t, sv.gather.queue_count, 0)

	// One vote per team is not enough; two per team cancels the gather.
	alpha := sv.gather.roster[0:3]
	bravo := sv.gather.roster[3:6]
	gtest_say(gtest_find_client(all, alpha[0]), "!cancel")
	gtest_say(gtest_find_client(all, bravo[0]), "!cancel")
	gtest_pump(sv, all, 8)
	testing.expect(t, sv.gather.active, "one vote per team does not cancel")
	gtest_say(gtest_find_client(all, alpha[1]), "!cancel")
	gtest_say(gtest_find_client(all, bravo[1]), "!cancel")
	gtest_pump(sv, all, 8)
	testing.expect(t, !sv.gather.active && sv.gather.phase == net.Gather_Phase.Idle, "two votes per team cancel")
	aborted, aborted_text, aborted_ok := gtest_scalar(&sv.gather.db, "SELECT status FROM matches WHERE id = ?", {second_match})
	testing.expect(t, aborted_ok)
	testing.expect_value(t, aborted_text, "aborted")
	_ = aborted
	mmr_after_abort, _, mmr_after_ok := gtest_scalar(&sv.gather.db, "SELECT mmr FROM accounts WHERE id = ?", {ids[0]})
	testing.expect(t, mmr_after_ok)
	testing.expect_value(t, mmr_after_abort, mmr_before_abort)
}

// The waiting-room deathmatch: signed-in players opt in while remaining in the gather
// queue, play a 5-minute no-kill-limit map, have the map saved, rotate to a random next
// map, and lose the waiting room to the gather when six queue.
@(test)
gather_deathmatch_waiting_room :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	temp, temp_err := os.temp_directory(context.temp_allocator)
	testing.expectf(t, temp_err == nil, "temp directory: %v", temp_err)
	dir := utils.temp_path(temp, "soldatreloaded_dm_test")
	os.remove_all(dir)
	os.make_directory_all(dir)
	defer os.remove_all(dir)
	db_path := utils.temp_path(dir, "gather.db")
	now := i64(time.to_unix_seconds(time.now()))
	db, db_ok := gather_db_open(db_path)
	testing.expect(t, db_ok)
	names := [6]string{"D1", "D2", "D3", "D4", "D5", "D6"}
	tokens := [6]string{"d1", "d2", "d3", "d4", "d5", "d6"}
	for i in 0 ..< 6 {
		testing.expectf(t, gtest_seed_account(&db, names[i], tokens[i], 1000, now) != 0, "seed %s", names[i])
	}
	gather_db_close(&db)

	config: res.Server_Config = res.DEFAULT_SERVER_CONFIG
	config.server.port = GATHER_TEST_PORT_3
	config.server.hostname = "DM test"
	config.server.rcon = false
	config.lobby.public = false
	sv := new(Server)
	defer free(sv)
	testing.expect(t, server_init(sv, Options{
		config = &config, data_dir = game.DATA_DIR, first_map = "ctf_Guardian",
		weapons = res.GATHER_WEAPONS, gather = true, gather_db = db_path,
	}))
	defer server_destroy(sv)

	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Idle)
	testing.expect(t, !sv.gather.active)
	testing.expect_value(t, sv.gather.dm_map_count, GATHER_DM_POOL_MAX)
	testing.expect_value(t, sv.game.settings.mode, game.Game_Mode.Deathmatch)
	testing.expect(t, sv.map_name.length > 0, "an idle deathmatch map is loaded")
	if _, paused := sv.game.round.phase.(game.Paused); !paused {
		testing.expect(t, false, "the idle deathmatch starts paused with nobody opted in")
	}
	{
		in_pool := false
		for name in GATHER_DM_MAP_POOL {
			in_pool ||= utils.short_string_text(&sv.map_name) == name
			testing.expect(t, name != "ctf_Ash", "a deathmatch pool never uses the CTF map ctf_Ash")
		}
		testing.expect(t, in_pool, "the idle map is one of the five deathmatch maps")
	}
	for thing in sv.game.world.things do if thing.kind == .Alpha_Flag || thing.kind == .Bravo_Flag do testing.expect(t, false, "a deathmatch map has no flags")

	clients: [6]^GTest_Client
	for i in 0 ..< 6 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], GATHER_TEST_PORT_3), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([]^GTest_Client, len(clients), context.temp_allocator)
	copy(live, clients[:])
	for _ in 0 ..< 240 {
		ready := true
		for c in clients do ready = ready && c.welcomed && c.has_state && c.has_pool
		if ready do break
		gtest_pump(sv, live, 1)
	}
	for c in clients {
		testing.expectf(t, c.welcomed, "%s was welcomed", c.name)
		testing.expectf(t, !c.state.dm_joined, "%s starts out of deathmatch", c.name)
		testing.expectf(t, c.state.dm_count == 0, "%s sees an empty waiting room", c.name)
	}

	// Two players queue, then opt in to the waiting-room deathmatch and stay queued.
	for i in 0 ..< 2 do gtest_action(clients[i], .Join_Queue, 0)
	gtest_pump(sv, live, 8)
	testing.expect_value(t, sv.gather.queue_count, 2)
	gtest_action(clients[0], .Join_Deathmatch, 0)
	gtest_pump(sv, live, 8)
	testing.expect(t, sv.players[clients[0].slot].dm_joined, "one player can enter the waiting room")
	testing.expect_value(t, clients[0].state.dm_count, u8(1))
	if _, paused := sv.game.round.phase.(game.Paused); !paused {
		testing.expect(t, false, "the deathmatch clock waits for a second player")
	}
	gtest_action(clients[1], .Join_Deathmatch, 0)
	gtest_pump(sv, live, 12)
	for i in 0 ..< 2 {
		c := clients[i]
		testing.expectf(t, sv.players[c.slot].dm_joined, "%s is in deathmatch", c.name)
		testing.expect_value(t, sv.players[c.slot].team, res.Team.None)
		testing.expect_value(t, sv.players[c.slot].gather_queued, true)
		testing.expectf(t, c.state.dm_joined, "%s hears that it joined", c.name)
		testing.expectf(t, c.state.dm_count == 2, "%s hears two players", c.name)
		testing.expectf(t, c.state.dm_map.length > 0, "%s hears the deathmatch map", c.name)
		testing.expectf(t, c.map_mode == .Deathmatch, "%s got the deathmatch mode", c.name)
		testing.expect_value(t, c.map_limit, u16(0))
	}
	testing.expect_value(t, sv.game.settings.mode, game.Game_Mode.Deathmatch)
	if _, playing := sv.game.round.phase.(game.Playing); !playing {
		testing.expect(t, false, "a deathmatch round starts with two players")
	}
	dm_map := sv.map_name
	testing.expect(t, sv.game.round.time_left <= 5 * 60 * game.TICK_RATE, "a deathmatch map is at most five minutes")
	testing.expect(t, sv.game.round.time_left > 5 * 60 * game.TICK_RATE - 120, "a deathmatch map starts at about five minutes")
	for i in 0 ..< 2 {
		soldier := &sv.game.world.soldiers[clients[i].slot]
		testing.expectf(t, soldier.active && !soldier.vitals.dead, "%s is alive in the deathmatch", clients[i].name)
		testing.expect_value(t, soldier.team, res.Team.None)
	}

	// Leaving the room pauses the clock without touching the gather queue place; joining
	// again resumes the same map.
	gtest_action(clients[1], .Leave_Deathmatch, 0)
	gtest_pump(sv, live, 8)
	if _, paused := sv.game.round.phase.(game.Paused); !paused {
		testing.expect(t, false, "the deathmatch pauses when the room drops below two")
	}
	testing.expect_value(t, sv.players[clients[1].slot].team, res.Team.Spectator)
	testing.expect_value(t, sv.players[clients[1].slot].gather_queued, true)
	testing.expect_value(t, clients[1].state.dm_count, u8(1))
	gtest_action(clients[1], .Join_Deathmatch, 0)
	gtest_pump(sv, live, 8)
	if _, playing := sv.game.round.phase.(game.Playing); !playing {
		testing.expect(t, false, "the deathmatch resumes when a second player returns")
	}
	testing.expect_value(t, clients[1].state.dm_count, u8(2))

	// No kill limit: a huge tally and capture count leave the map running; only the
	// clock ends it.
	sv.game.round.captures[.Alpha] = 99
	sv.game.world.soldiers[clients[0].slot].tally.kills = 99
	gtest_pump(sv, live, 8)
	if _, playing := sv.game.round.phase.(game.Playing); !playing {
		testing.expect(t, false, "the deathmatch ended at a kill or capture limit")
	}

	// Inject one kill tick into the waiting-room stats.
	a := clients[0].slot
	b := clients[1].slot
	sa.clear(&sv.game.output.events)
	sa.clear(&sv.game.output.rulings)
	sa.push_back(&sv.game.output.events, game.Fired{soldier = a, weapon = .AK74})
	sa.push_back(&sv.game.output.rulings, game.Damage{attacker = a, target = b, weapon = .AK74, amount = 70, part = 1, health_before = 100})
	sa.push_back(&sv.game.output.rulings, game.Kill{killer = a, target = b, weapon = .AK74, part = 0})
	gather_observe_tick(sv)
	a_account := sv.players[a].account_id
	b_account := sv.players[b].account_id
	a_kills, b_deaths: i64
	for i in 0 ..< sv.gather.dm_player_count {
		p := &sv.gather.dm_players[i]
		if p.account_id == a_account do a_kills = p.kills
		if p.account_id == b_account do b_deaths = p.deaths
	}
	testing.expect_value(t, a_kills, i64(1))
	testing.expect_value(t, b_deaths, i64(1))

	// The clock runs out: the map is written, and the next random map is told to clients.
	sv.game.round.time_left = 2
	gtest_pump(sv, live, 5)
	if _, ended := sv.game.round.phase.(game.Ended); !ended {
		testing.expect(t, false, "the deathmatch did not end at the clock")
	}
	testing.expect(t, sv.gather.dm_recorded, "the timed-out map was recorded")
	rounds, _, rounds_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM deathmatch_rounds", nil)
	testing.expect(t, rounds_ok)
	testing.expect_value(t, rounds, i64(1))
	_, reason_text, reason_ok := gtest_scalar(&sv.gather.db, "SELECT reason FROM deathmatch_rounds ORDER BY id DESC LIMIT 1", nil)
	testing.expect(t, reason_ok)
	testing.expect_value(t, reason_text, "time")
	_, map_text, map_ok := gtest_scalar(&sv.gather.db, "SELECT map_name FROM deathmatch_rounds ORDER BY id DESC LIMIT 1", nil)
	testing.expect(t, map_ok)
	testing.expect_value(t, map_text, utils.short_string_text(&dm_map))
	stat_rows, _, stat_rows_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM deathmatch_stats", nil)
	testing.expect(t, stat_rows_ok)
	testing.expect_value(t, stat_rows, i64(2))
	a_won, _, a_won_ok := gtest_scalar(&sv.gather.db, "SELECT won FROM deathmatch_stats WHERE account_id = ?", {a_account})
	testing.expect(t, a_won_ok)
	testing.expect_value(t, a_won, i64(1))
	b_won, _, b_won_ok := gtest_scalar(&sv.gather.db, "SELECT won FROM deathmatch_stats WHERE account_id = ?", {b_account})
	testing.expect(t, b_won_ok)
	testing.expect_value(t, b_won, i64(0))
	dm_ratings, _, dm_ratings_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM deathmatch_ratings", nil)
	testing.expect(t, dm_ratings_ok)
	testing.expect_value(t, dm_ratings, i64(2))
	a_mmr, _, a_mmr_ok := gtest_scalar(&sv.gather.db, "SELECT mmr FROM deathmatch_ratings WHERE account_id = ?", {a_account})
	testing.expect(t, a_mmr_ok)
	testing.expect(t, a_mmr > 1000, "the deathmatch winner gained deathmatch MMR")
	b_mmr, _, b_mmr_ok := gtest_scalar(&sv.gather.db, "SELECT mmr FROM deathmatch_ratings WHERE account_id = ?", {b_account})
	testing.expect(t, b_mmr_ok)
	testing.expect(t, b_mmr < 1000, "the deathmatch loser lost deathmatch MMR")
	db_kills, _, db_kills_ok := gtest_scalar(&sv.gather.db, "SELECT kills FROM deathmatch_stats WHERE account_id = ?", {a_account})
	testing.expect(t, db_kills_ok)
	testing.expect_value(t, db_kills, i64(1))
	db_deaths, _, db_deaths_ok := gtest_scalar(&sv.gather.db, "SELECT deaths FROM deathmatch_stats WHERE account_id = ?", {b_account})
	testing.expect(t, db_deaths_ok)
	testing.expect_value(t, db_deaths, i64(1))
	// The deathmatch round stores the weapon breakdown too.
	dm_weapon_rows, _, dm_weapon_rows_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM deathmatch_weapon_stats", nil)
	testing.expect(t, dm_weapon_rows_ok)
	testing.expect_value(t, dm_weapon_rows, i64(1))
	dm_weapon_kills, _, dm_weapon_kills_ok := gtest_scalar(&sv.gather.db, "SELECT kills FROM deathmatch_weapon_stats WHERE account_id = ? AND weapon = 'AK-74'", {a_account})
	testing.expect(t, dm_weapon_kills_ok)
	testing.expect_value(t, dm_weapon_kills, i64(1))
	dm_weapon_shots, _, dm_weapon_shots_ok := gtest_scalar(&sv.gather.db, "SELECT shots_fired FROM deathmatch_weapon_stats WHERE account_id = ? AND weapon = 'AK-74'", {a_account})
	testing.expect(t, dm_weapon_shots_ok)
	testing.expect_value(t, dm_weapon_shots, i64(1))

	// The countdown passes and the next random map starts with the two still opted in.
	gtest_pump(sv, live, game.ROUND_END_TICKS + 25)
	testing.expect(t, utils.short_string_text(&sv.map_name) != utils.short_string_text(&dm_map), "the next deathmatch map is a different one")
	testing.expect_value(t, sv.game.settings.mode, game.Game_Mode.Deathmatch)
	if _, playing := sv.game.round.phase.(game.Playing); !playing {
		testing.expect(t, false, "the next deathmatch map starts with the opted-in players")
	}
	testing.expect(t, sv.game.round.time_left > 5 * 60 * game.TICK_RATE - 120, "the next map gets a full five minutes")

	// The other four queue; the sixth starts a gather, which interrupts and records the
	// deathmatch waiting-room map and pulls everyone into the team map vote.
	for i in 2 ..< 6 do gtest_action(clients[i], .Join_Queue, 0)
	for _ in 0 ..< 240 {
		gtest_pump(sv, live, 1)
		if sv.gather.active do break
	}
	testing.expect(t, sv.gather.active, "the sixth queue join starts a gather")
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Vote)
	testing.expect_value(t, sv.gather.dm_player_count, 0)
	for c in clients do testing.expectf(t, !sv.players[c.slot].dm_joined, "%s left the waiting room for the gather", c.name)
	rounds_after, _, rounds_after_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM deathmatch_rounds", nil)
	testing.expect(t, rounds_after_ok)
	testing.expect_value(t, rounds_after, i64(2))
	gather_reason, _, gather_reason_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM deathmatch_rounds WHERE reason = 'gather'", nil)
	testing.expect(t, gather_reason_ok)
	testing.expect_value(t, gather_reason, i64(1))
	stat_rows_after, _, stat_rows_after_ok := gtest_scalar(&sv.gather.db, "SELECT COUNT(*) FROM deathmatch_stats", nil)
	testing.expect(t, stat_rows_after_ok)
	testing.expect_value(t, stat_rows_after, i64(4))
}

// !ffr: a team's current map can be forfeited only after a minute of round play, and
// only when all three of its players say it; the opponent gets the map and the series
// continues. !ff: all three of a team surrender the gather; the opponent wins it and the
// completed match updates MMR.
@(test)
gather_forfeit_commands :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	temp, temp_err := os.temp_directory(context.temp_allocator)
	testing.expectf(t, temp_err == nil, "temp directory: %v", temp_err)
	dir := utils.temp_path(temp, "soldatreloaded_gather_forfeit_test")
	os.remove_all(dir)
	os.make_directory_all(dir)
	defer os.remove_all(dir)
	db_path := utils.temp_path(dir, "gather.db")
	now := i64(time.to_unix_seconds(time.now()))
	db, db_ok := gather_db_open(db_path)
	testing.expect(t, db_ok)
	names := [6]string{"F1", "F2", "F3", "F4", "F5", "F6"}
	tokens := [6]string{"ff1", "ff2", "ff3", "ff4", "ff5", "ff6"}
	for i in 0 ..< 6 {
		testing.expectf(t, gtest_seed_account(&db, names[i], tokens[i], 1000, now) != 0, "seed %s", names[i])
	}
	gather_db_close(&db)

	port := u16(40050)
	config: res.Server_Config
	sv := gtest_start_gather(t, &config, port, db_path)
	defer server_destroy(sv)
	defer free(sv)

	clients: [6]^GTest_Client
	for i in 0 ..< 6 {
		c := new(GTest_Client)
		clients[i] = c
		testing.expectf(t, gtest_open(c, names[i], tokens[i], port), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([]^GTest_Client, len(clients), context.temp_allocator)
	copy(live, clients[:])
	for _ in 0 ..< 180 {
		ready := true
		for c in clients do ready = ready && c.welcomed && c.has_state
		if ready do break
		gtest_pump(sv, live, 1)
	}
	for c in clients do testing.expectf(t, c.welcomed && c.has_state, "%s connected and got the gather state", c.name)

	// Start map 1.
	for c in live do gtest_action(c, .Join_Queue, 0)
	for _ in 0 ..< 120 {
		gtest_pump(sv, live, 1)
		if sv.gather.active && sv.gather.phase == .Vote do break
	}
	testing.expect(t, sv.gather.active && sv.gather.phase == .Vote, "the gather forms")
	alpha := sv.gather.roster[:3]
	bravo := sv.gather.roster[3:]
	for s in alpha do gtest_action(gtest_find_client(live, s), .Vote, 0)
	gtest_pump(sv, live, 6)
	sv.gather.vote_deadline = sv.ticks
	gtest_pump(sv, live, 8)
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Playing)
	gtest_skip_map_start(sv, live)
	match_id := sv.gather.match_id

	// Before one minute of play, !ffr is refused outright and records no votes.
	for s in alpha do gtest_say(gtest_find_client(live, s), "!ffr")
	gtest_pump(sv, live, 4)
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Playing)
	for s in alpha do testing.expect(t, !sv.gather.ffr_votes[s], "an early !ffr is not counted")

	// After a minute of round play, two votes are not enough; the third gives the map
	// to Bravo and opens map 2's vote.
	sv.game.round.time_left = sv.game.settings.time_limit - 61 * game.TICK_RATE
	gtest_pump(sv, live, 1)
	gtest_say(gtest_find_client(live, alpha[0]), "!ffr")
	gtest_say(gtest_find_client(live, alpha[1]), "!ffr")
	gtest_pump(sv, live, 4)
	testing.expect(t, sv.gather.active && sv.gather.phase == net.Gather_Phase.Playing, "two !ffr votes do not forfeit the map")
	gtest_say(gtest_find_client(live, alpha[2]), "!ffr")
	gtest_pump(sv, live, 8)
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Vote)
	testing.expect_value(t, sv.gather.map_results[0], net.Gather_Side.Bravo)
	testing.expect_value(t, sv.gather.bravo_wins, 1)
	testing.expect_value(t, sv.gather.maps_played, 1)
	map_winner, map_winner_text, map_winner_ok := gtest_scalar(&sv.gather.db, "SELECT winner_team FROM match_maps WHERE match_id = ? AND map_number = 1", {match_id})
	testing.expect(t, map_winner_ok)
	testing.expect_value(t, map_winner_text, "bravo")
	_ = map_winner

	// Bravo picks and starts map 2. All three Alpha players then surrender the gather;
	// only the completed map 1 is recorded, Bravo wins the match and MMR moves.
	for s in bravo do gtest_action(gtest_find_client(live, s), .Vote, 0)
	gtest_pump(sv, live, 6)
	sv.gather.vote_deadline = sv.ticks
	gtest_pump(sv, live, 8)
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Playing)
	testing.expect_value(t, sv.gather.map_number, 2)
	gtest_skip_map_start(sv, live)
	alpha_account := sv.players[alpha[0]].account_id
	mmr_before, _, mmr_before_ok := gtest_scalar(&sv.gather.db, "SELECT mmr FROM accounts WHERE id = ?", {alpha_account})
	testing.expect(t, mmr_before_ok)
	gtest_say(gtest_find_client(live, alpha[0]), "!ff")
	gtest_say(gtest_find_client(live, alpha[1]), "!ff")
	gtest_pump(sv, live, 4)
	testing.expect(t, sv.gather.active && sv.gather.phase == net.Gather_Phase.Playing, "two !ff votes do not end the gather")
	gtest_say(gtest_find_client(live, alpha[2]), "!ff")
	gtest_pump(sv, live, 8)
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Honour)
	testing.expect_value(t, sv.gather.final_winner, net.Gather_Side.Bravo)
	testing.expect_value(t, sv.gather.alpha_wins, 0)
	testing.expect_value(t, sv.gather.bravo_wins, 1)
	testing.expectf(t, sv.gather.maps_played == 1, "the unfinished map is not recorded")
	if _, ended := sv.game.round.phase.(game.Ended); !ended do testing.expect(t, false, "the forfeited map is stopped")
	status, status_text, status_ok := gtest_scalar(&sv.gather.db, "SELECT status FROM matches WHERE id = ?", {match_id})
	testing.expect(t, status_ok)
	testing.expect_value(t, status_text, "completed")
	_ = status
	match_winner, match_winner_text, match_winner_ok := gtest_scalar(&sv.gather.db, "SELECT winner_team FROM matches WHERE id = ?", {match_id})
	testing.expect(t, match_winner_ok)
	testing.expect_value(t, match_winner_text, "bravo")
	_ = match_winner
	mmr_after, _, mmr_after_ok := gtest_scalar(&sv.gather.db, "SELECT mmr FROM accounts WHERE id = ?", {alpha_account})
	testing.expect(t, mmr_after_ok)
	testing.expect(t, mmr_after != mmr_before, "the forfeit counts for MMR")
}

@(test)
gather_script_managed_server_mode :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	config: res.Server_Config = res.DEFAULT_SERVER_CONFIG
	config.server.port = GATHER_SCRIPT_MANAGED_PORT
	config.server.rcon = false
	config.maps = {"ctf_Guardian", "ctf_Rotten"}
	config.gather.script_managed = true
	sv := new(Server)
	defer free(sv)
	testing.expect(t, server_init(sv, Options{
		config = &config, data_dir = game.DATA_DIR, first_map = "ctf_Guardian",
		weapons = res.GATHER_WEAPONS, gather = true, lobby = true,
	}))
	defer server_destroy(sv)

	testing.expect(t, !sv.options.gather && !sv.options.lobby, "script-managed mode suppresses the integrated queue and lobby")
	testing.expect(t, !sv.gather.enabled && !sv.gather.stats_enabled, "no integrated gather database is required")
	testing.expect_value(t, sv.settings.mode, game.Game_Mode.CTF)
	testing.expect_value(t, server_map(sv), "ctf_Guardian")
	testing.expect(t, len(sv.maps) == 2 && sv.maps[1] == "ctf_Rotten", "the configured CTF rotation is preserved")

	guest := new(GTest_Client)
	defer free(guest)
	testing.expect(t, gtest_open(guest, "Gatherbot guest", "", GATHER_SCRIPT_MANAGED_PORT))
	defer if guest.link.host != nil do net.net_close(&guest.link)
	clients := make([]^GTest_Client, 1, context.temp_allocator)
	clients[0] = guest
	for _ in 0 ..< 120 {
		gtest_pump(sv, clients, 1)
		if guest.welcomed || guest.denied do break
	}
	testing.expect(t, guest.welcomed && !guest.denied, "script-managed mode admits players without Reloaded account tokens")
}
