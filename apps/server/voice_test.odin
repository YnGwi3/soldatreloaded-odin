package server

import sa "core:container/small_array"
import "core:crypto/sha2"
import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"

import "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"

// The voice relay's server tests: real sockets and a real SQLite gather database, on
// their own ports (40050, 40051) so they don't collide with the gather/party tests.
//
//   odin test apps/server -define:ODIN_TEST_THREADS=1
//
// The rules proved here:
//  - gather idle and its deathmatch: every joined player but the sender hears it,
//    spectators included;
//  - a gather in Vote and in Playing: only the sender's teammates hear it, opponents
//    and spectators hear nothing, and a spectator's own frame reaches nobody;
//  - a public CTF round while Playing: only teammates hear it; in deathmatch mode and
//    outside the round (an ended round) everyone joined but the sender hears it;
//  - malformed frames, a guest without Hello, and a spectator in a team game are dropped;
//  - the server stamps the sender's slot (whatever the frame claimed) and keeps seq/data.
//
// Voice travels unreliable, and ENet drops unreliable packets when a peer is throttled
// (its snapshot stream makes that happen now and then). A frame is therefore sent again
// until every expected listener has heard it, as a real client's 50 frames a second do;
// the checks are then about routing, never about one packet's luck.

VOICE_TEST_PORT_GATHER :: 40050
VOICE_TEST_PORT_PUBLIC :: 40051
VOICE_TEST_PORT_STATUS :: 40052

// The tests read data/ and write no configs; they run from the repository's root and step
// into assets/ once. (No @(init): this package is imported by tests/server, whose own
// init enters assets, and a second chdir would fail.)
vtest_enter_assets :: proc() {
	if os.exists("assets/data") {
		if os.change_directory("assets") != nil do panic("run the tests from the repository's root, where assets/ is")
	}
}

// A client that remembers the voice frames it heard and the gather state it was told.
VTest_Client :: struct {
	link:      net.Link,
	name:      string,
	token:     string,
	slot:      game.Soldier_Id,
	welcomed:  bool,
	denied:    bool,
	closed:    bool,
	state:     net.Msg_Gather_State,
	has_state: bool,
	pool:      net.Msg_Gather_Pool,
	has_pool:  bool,
	voices:    sa.Small_Array(32, net.Msg_Voice),
	voice_statuses: sa.Small_Array(32, net.Msg_Voice_Status),
}

vtest_open :: proc(c: ^VTest_Client, name, token: string, port: u16) -> bool {
	c^ = {name = name, token = token}
	return net.net_connect(&c.link, "127.0.0.1", port)
}

vtest_send_hello :: proc(c: ^VTest_Client) {
	hello := net.Msg_Hello{
		version   = net.VERSION,
		primary   = .AK74,
		secondary = .Knife,
		hwid      = utils.short_string(11, "0123456789A"),
	}
	utils.short_string_set(&hello.name, c.name)
	utils.short_string_set(&hello.token, c.token)
	net.net_send_message(c.link.peer, .Hello, net.msg_hello, &hello)
}

vtest_pump_client :: proc(c: ^VTest_Client) {
	e: net.Event
	for c.link.host != nil && net.net_poll(&c.link, &e, 0) != .None {
		switch e.kind {
		case .None:
		case .Connect:
			vtest_send_hello(c)
		case .Disconnect:
			c.closed = true
		case .Message:
			b := net.buffer_reader(e.data[:e.size])
			kind: net.Msg_Kind
			net.msg_kind(&b, &kind)
			#partial switch e.msg {
			case .Welcome:
				m: net.Msg_Welcome
				net.msg_welcome(&b, &m)
				c.slot = m.slot
				c.welcomed = true
			case .Denied:
				m: net.Msg_Denied
				net.msg_denied(&b, &m)
				c.denied = true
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
			case .Voice:
				m: net.Msg_Voice
				net.msg_voice(&b, &m)
				sa.append(&c.voices, m)
			case .Voice_Status:
				m: net.Msg_Voice_Status
				net.msg_voice_status(&b, &m)
				sa.append(&c.voice_statuses, m)
			}
		}
	}
}

// A raw connection that never says Hello, for the guest case.
VTest_Raw :: struct {
	link:      net.Link,
	connected: bool,
	denied:    bool,
	closed:    bool,
}

vtest_raw_pump :: proc(r: ^VTest_Raw) {
	e: net.Event
	for r.link.host != nil && net.net_poll(&r.link, &e, 0) != .None {
		switch e.kind {
		case .None:
		case .Connect:
			r.connected = true
		case .Disconnect:
			r.closed = true
		case .Message:
			if e.msg == .Denied {
				b := net.buffer_reader(e.data[:e.size])
				kind: net.Msg_Kind
				net.msg_kind(&b, &kind)
				m: net.Msg_Denied
				net.msg_denied(&b, &m)
				r.denied = true
			}
		}
	}
}

vtest_pump :: proc(sv: ^Server, clients: []^VTest_Client, ticks: int) {
	for _ in 0 ..< ticks {
		server_pump(sv, 1.0 / f64(game.TICK_RATE))
		for c in clients do vtest_pump_client(c)
		time.sleep(time.Millisecond)
	}
}

vtest_wait_ready :: proc(sv: ^Server, clients: []^VTest_Client, with_state: bool) -> bool {
	for _ in 0 ..< 240 {
		ready := true
		for c in clients do ready = ready && c.welcomed && (!with_state || c.has_state)
		if ready do return true
		vtest_pump(sv, clients, 1)
	}
	return false
}

vtest_wait_teams :: proc(sv: ^Server, clients: []^VTest_Client, teams: []res.Team) -> bool {
	for _ in 0 ..< 180 {
		ready := true
		for c, i in clients do ready = ready && sv.game.world.soldiers[c.slot].team == teams[i]
		if ready do return true
		vtest_pump(sv, clients, 1)
	}
	return false
}

vtest_client_of :: proc(clients: []^VTest_Client, slot: game.Soldier_Id) -> ^VTest_Client {
	for c in clients do if c.slot == slot do return c
	return nil
}

vtest_say :: proc(c: ^VTest_Client, text: string) {
	m := net.Msg_Chat{text = utils.short_string(128, text)}
	net.net_send_message(c.link.peer, .Chat, net.msg_chat, &m)
}

vtest_action :: proc(c: ^VTest_Client, action: net.Gather_Action, map_index: u8 = 0, target: u8 = 0) {
	m := net.Msg_Gather_Action{action = action, map_index = map_index, target = target}
	net.net_send_message(c.link.peer, .Gather_Action, net.msg_gather_action, &m)
}

// A frame whose bytes are recognisable by `pattern`, with whatever slot the client claims.
vtest_pattern_byte :: proc(pattern: u8, i: int) -> u8 {
	return u8((int(pattern) * 37 + i * 7 + 3) & 0xff)
}

vtest_voice_message :: proc(seq: u16, pattern: u8, claimed_slot: u8 = 0xEE) -> net.Msg_Voice {
	m := net.Msg_Voice{slot = claimed_slot, seq = seq}
	for i in 0 ..< net.VOICE_FRAME_BYTES do m.data[i] = vtest_pattern_byte(pattern, i)
	return m
}

vtest_send_voice :: proc(c: ^VTest_Client, seq: u16, pattern: u8, claimed_slot: u8 = 0xEE) {
	m := vtest_voice_message(seq, pattern, claimed_slot)
	net.net_send_message(c.link.peer, .Voice, net.msg_voice, &m)
}

vtest_send_voice_status :: proc(c: ^VTest_Client, claimed_slot: u8, mic_muted, deafened: bool) {
	m := net.Msg_Voice_Status{slot = claimed_slot, present = true, mic_muted = mic_muted, deafened = deafened}
	net.net_send_message(c.link.peer, .Voice_Status, net.msg_voice_status, &m)
}

vtest_voice_status_for :: proc(c: ^VTest_Client, slot: game.Soldier_Id) -> (status: net.Msg_Voice_Status, found: bool) {
	for &seen in sa.slice(&c.voice_statuses) {
		if seen.slot == u8(slot) do status, found = seen, true
	}
	return
}

// A .Voice with only its kind: shorter than a frame, so it must be dropped.
vtest_send_truncated_voice :: proc(c: ^VTest_Client) {
	buf: [4]u8
	b := net.buffer_writer(buf[:])
	kind := net.Msg_Kind.Voice
	net.msg_kind(&b, &kind)
	net.net_send(c.link.peer, .Voice, net.buffer_written(&b))
}

// A whole .Voice frame with one byte too many: too long, so it must be dropped.
vtest_send_trailing_voice :: proc(c: ^VTest_Client) {
	buf: [net.MTU]u8
	m := vtest_voice_message(0, 0)
	bytes := net.build(buf[:], .Voice, net.msg_voice, &m)
	if bytes == nil do return
	bytes = buf[:len(bytes) + 1]
	bytes[len(bytes) - 1] = 0xAA
	net.net_send(c.link.peer, .Voice, bytes)
}

vtest_clear_voices :: proc(clients: []^VTest_Client) {
	for c in clients do sa.clear(&c.voices)
}

vtest_voice_count :: proc(c: ^VTest_Client, seq: u16) -> int {
	n := 0
	for &m in sa.slice(&c.voices) do if m.seq == seq do n += 1
	return n
}

// Whether the latest gather state shows `slot` sending voice (the roster's mic).
vtest_voice_shown :: proc(state: ^net.Msg_Gather_State, slot: game.Soldier_Id) -> bool {
	for i in 0 ..< int(state.roster_count) {
		if state.roster[i].slot == u8(slot) do return state.roster[i].voice
	}
	return false
}

vtest_contains :: proc(clients: []^VTest_Client, c: ^VTest_Client) -> bool {
	for other in clients do if other == c do return true
	return false
}

// Send `sender`'s frame until every expected listener has at least one copy (or, when
// nobody should hear it, a few times so a wrong relay would show), then let any straggler
// settle. Unreliable ENet may drop a copy, so duplicates are fine; the routing is what is
// being proved.
vtest_voice_deliver :: proc(sv: ^Server, clients: []^VTest_Client, sender: ^VTest_Client, seq: u16, pattern: u8, claimed_slot: u8, expect: []^VTest_Client) {
	if len(expect) == 0 {
		for _ in 0 ..< 6 {
			vtest_send_voice(sender, seq, pattern, claimed_slot)
			vtest_pump(sv, clients, 4)
		}
		vtest_pump(sv, clients, 8)
		return
	}
	for _ in 0 ..< 40 {
		all := true
		for c in expect do if vtest_voice_count(c, seq) == 0 do all = false
		if all do break
		vtest_send_voice(sender, seq, pattern, claimed_slot)
		vtest_pump(sv, clients, 4)
	}
	vtest_pump(sv, clients, 8)
}

// `c` heard voice `seq` at least once, and every copy carries the sender's slot and the
// frame's data.
vtest_expect_voice :: proc(t: ^testing.T, c: ^VTest_Client, seq: u16, sender_slot: game.Soldier_Id, pattern: u8, what: string) {
	count := 0
	intact := true
	for &m in sa.slice(&c.voices) {
		if m.seq != seq do continue
		count += 1
		if m.slot != u8(sender_slot) do intact = false
		for i in 0 ..< net.VOICE_FRAME_BYTES {
			if m.data[i] != vtest_pattern_byte(pattern, i) {
				intact = false
				break
			}
		}
	}
	testing.expectf(t, count > 0 && intact, "%s: %s heard voice seq %d with slot %d and the frame's data (heard %d copies, all intact %v)", what, c.name, seq, int(sender_slot), count, intact)
}

vtest_expect_no_voice :: proc(t: ^testing.T, c: ^VTest_Client, seq: u16, what: string) {
	count := vtest_voice_count(c, seq)
	testing.expectf(t, count == 0, "%s: %s heard no voice seq %d (heard it %d times)", what, c.name, seq, count)
}

vtest_expect_silent :: proc(t: ^testing.T, c: ^VTest_Client, what: string) {
	testing.expectf(t, sa.len(c.voices) == 0, "%s: %s heard no voice at all (heard %d frames)", what, c.name, sa.len(c.voices))
}

// Every client in `expect` heard `seq`, and every other client (the sender included)
// did not.
vtest_check_voice :: proc(t: ^testing.T, clients: []^VTest_Client, expect: []^VTest_Client, seq: u16, sender: ^VTest_Client, pattern: u8, what: string) {
	for c in clients {
		if vtest_contains(expect, c) {
			vtest_expect_voice(t, c, seq, sender.slot, pattern, what)
		} else {
			vtest_expect_no_voice(t, c, seq, what)
		}
	}
}

// Send malformed .Voice frames from a joined client until the server has plainly handled
// some of them (its heard-from count rose). True if it did.
vtest_malformed_burst :: proc(sv: ^Server, clients: []^VTest_Client, sender: ^VTest_Client) -> bool {
	seen := false
	prev := sv.players[sender.slot].messages
	for _ in 0 ..< 12 {
		vtest_send_truncated_voice(sender)
		vtest_send_trailing_voice(sender)
		vtest_pump(sv, clients, 1)
		cur := sv.players[sender.slot].messages
		if cur > prev do seen = true
		prev = cur
	}
	vtest_pump(sv, clients, 8)
	return seen
}

// ---------------------------------------------------------------------------------
// The gather database and servers the tests start

vtest_temp_db :: proc(t: ^testing.T, dir_name: string) -> (dir, db_path: string, db: Gather_DB, ok: bool) {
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

vtest_seed_account :: proc(db: ^Gather_DB, username, token: string, mmr: i32, now: i64) -> i64 {
	stmt, prepared := gdb_prepare(db.conn, `INSERT INTO accounts (username, password_hash, created_at, mmr) VALUES (?, 'x', ?, ?)`)
	if !prepared || stmt == nil do return 0
	ok := gdb_bind_text(stmt, 1, username) && gdb_bind_i64(stmt, 2, now) && gdb_bind_i64(stmt, 3, i64(mmr))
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

vtest_start_gather :: proc(t: ^testing.T, config: ^res.Server_Config, port: u16, db_path: string) -> ^Server {
	config^ = res.DEFAULT_SERVER_CONFIG
	config.server.port = port
	config.server.hostname = "Voice gather test"
	config.server.rcon = false
	config.lobby.public = false
	sv := new(Server)
	ok := server_init(sv, Options{
		config    = config,
		data_dir  = game.DATA_DIR,
		first_map = "ctf_Guardian",
		weapons   = res.GATHER_WEAPONS,
		gather    = true,
		waiting_games = true, // legacy waiting-room deathmatch/SSM tests
		gather_db = db_path,
	})
	testing.expectf(t, ok, "the gather server starts on port %d", port)
	return sv
}

vtest_start_public :: proc(t: ^testing.T, config: ^res.Server_Config, port: u16) -> ^Server {
	config^ = res.DEFAULT_SERVER_CONFIG
	config.server.port = port
	config.server.hostname = "Voice public test"
	config.server.rcon = false
	config.lobby.public = false
	sv := new(Server)
	ok := server_init(sv, Options{
		config    = config,
		data_dir  = game.DATA_DIR,
		first_map = "ctf_Ash",
	})
	testing.expectf(t, ok, "the public server starts on port %d", port)
	return sv
}

// ---------------------------------------------------------------------------------
// Tests

@(test)
voice_status_relay_and_sync :: proc(t: ^testing.T) {
	vtest_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	config: res.Server_Config
	sv := vtest_start_public(t, &config, VOICE_TEST_PORT_STATUS)
	defer free(sv)
	defer server_destroy(sv)

	clients: [3]^VTest_Client
	for i in 0 ..< 2 {
		clients[i] = new(VTest_Client)
		vtest_open(clients[i], fmt.tprintf("VoiceStatus%d", i), "", VOICE_TEST_PORT_STATUS)
	}
	defer for c in clients do if c != nil {
		if c.link.host != nil do net.net_close(&c.link)
		free(c)
	}
	if !testing.expect(t, vtest_wait_ready(sv, clients[:2], false), "the initial clients join") do return

	vtest_send_voice_status(clients[0], u8(clients[1].slot), true, false) // claim another player's slot
	vtest_pump(sv, clients[:2], 8)
	status, got := vtest_voice_status_for(clients[1], clients[0].slot)
	testing.expect(t, got && status.present && status.mic_muted && !status.deafened, "the server relays the sender's mic mute and stamps its slot")

	clients[2] = new(VTest_Client)
	vtest_open(clients[2], "VoiceStatusLate", "", VOICE_TEST_PORT_STATUS)
	if !testing.expect(t, vtest_wait_ready(sv, clients[:], false), "the late client joins") do return
	status, got = vtest_voice_status_for(clients[2], clients[0].slot)
	testing.expect(t, got && status.present && status.mic_muted && !status.deafened, "a late client receives the current roster voice state")

	vtest_send_voice_status(clients[0], 0xEE, true, true)
	vtest_pump(sv, clients[:], 8)
	for c in clients[1:] {
		status, got = vtest_voice_status_for(c, clients[0].slot)
		testing.expect(t, got && status.present && status.mic_muted && status.deafened, "the deafen state reaches other clients")
	}

	net.net_close(&clients[0].link)
	vtest_pump(sv, clients[1:], 8)
	for c in clients[1:] {
		status, got = vtest_voice_status_for(c, clients[0].slot)
		testing.expect(t, got && !status.present, "leaving clears the player's voice status")
	}
}

@(test)
voice_gather_lobby_and_teams :: proc(t: ^testing.T) {
	vtest_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	dir, db_path, db, db_ok := vtest_temp_db(t, "soldatreloaded_voice_gather_test")
	defer os.remove_all(dir)
	if !testing.expect(t, db_ok, "the gather database opens") do return
	now := i64(time.to_unix_seconds(time.now()))
	names := [7]string{"VoiceA1", "VoiceA2", "VoiceA3", "VoiceB1", "VoiceB2", "VoiceB3", "VoiceSpec"}
	tokens := [7]string{"voice-token-1", "voice-token-2", "voice-token-3", "voice-token-4", "voice-token-5", "voice-token-6", "voice-token-7"}
	mmrs := [7]i32{1000, 1020, 1040, 1060, 1080, 1100, 1200}
	for i in 0 ..< 7 {
		testing.expectf(t, vtest_seed_account(&db, names[i], tokens[i], mmrs[i], now) != 0, "seed %s", names[i])
	}
	gather_db_close(&db)

	config: res.Server_Config
	sv := vtest_start_gather(t, &config, VOICE_TEST_PORT_GATHER, db_path)
	defer free(sv)
	defer server_destroy(sv)

	clients: [7]^VTest_Client
	for i in 0 ..< 7 {
		c := new(VTest_Client)
		clients[i] = c
		testing.expectf(t, vtest_open(c, names[i], tokens[i], VOICE_TEST_PORT_GATHER), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([]^VTest_Client, len(clients), context.temp_allocator)
	copy(live, clients[:])
	if !testing.expect(t, vtest_wait_ready(sv, live, true), "all seven connected and told the idle gather") do return
	spec := clients[6]

	// --- Idle gather: the waiting room is all-chat, spectators included. ---
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Idle)
	testing.expect(t, !sv.gather.active, "the gather is idle")
	testing.expect(t, !voice_team_only(sv), "the idle gather is not team-only")
	testing.expect_value(t, sv.game.world.soldiers[spec.slot].team, res.Team.Spectator)

	// Client 0 claims the spectator's slot; the server must stamp its own slot instead.
	vtest_clear_voices(live)
	vtest_voice_deliver(sv, live, clients[0], 11, 11, u8(spec.slot), live[1:])
	vtest_check_voice(t, live, live[1:], 11, clients[0], 11, "gather idle")

	// A spectator's voice is heard in the lobby too; everyone but the sender hears it.
	vtest_clear_voices(live)
	vtest_voice_deliver(sv, live, spec, 12, 12, 0xEE, live[:6])
	vtest_check_voice(t, live, live[:6], 12, spec, 12, "gather idle spectator sender")

	// Malformed frames from a joined player are dropped, even in the all-chat lobby.
	vtest_clear_voices(live)
	seen := vtest_malformed_burst(sv, live, clients[1])
	testing.expect(t, seen, "the server received the malformed frames")
	for c in live do vtest_expect_silent(t, c, "gather idle malformed")

	// --- Idle deathmatch: still not a team game, so still all-chat. ---
	vtest_action(clients[0], .Join_Deathmatch)
	vtest_action(spec, .Join_Deathmatch)
	for _ in 0 ..< 90 {
		vtest_pump(sv, live, 1)
		if _, playing := sv.game.round.phase.(game.Playing); playing do break
	}
	_, dm_playing := sv.game.round.phase.(game.Playing)
	testing.expect(t, dm_playing, "the idle deathmatch round plays with two players opted in")
	testing.expect_value(t, sv.gather.phase, net.Gather_Phase.Idle)
	testing.expect(t, !sv.gather.active, "the deathmatch runs while the gather is idle")
	testing.expect(t, !voice_team_only(sv), "deathmatch voice is all-chat even while its round plays")

	vtest_clear_voices(live)
	vtest_voice_deliver(sv, live, clients[0], 13, 13, 0xEE, live[1:])
	vtest_check_voice(t, live, live[1:], 13, clients[0], 13, "gather idle deathmatch")

	// --- Six solos queue: the accept window opens; all six accept and the map vote starts. ---
	for i in 0 ..< 6 do vtest_action(clients[i], .Join_Queue)
	for _ in 0 ..< 120 {
		vtest_pump(sv, live, 1)
		if sv.gather.phase == .Accept do break
	}
	if !testing.expect(t, sv.gather.phase == .Accept, "six solos open the accept window") do return
	for i in 0 ..< 6 do vtest_action(clients[i], .Accept_Gather)
	for _ in 0 ..< 180 {
		vtest_pump(sv, live, 1)
		if sv.gather.active && sv.gather.phase == .Vote do break
	}
	if !testing.expect(t, sv.gather.active && sv.gather.phase == .Vote, "all six accepting starts the gather's vote") do return
	testing.expect_value(t, sv.gather.roster_count, 6)

	alpha_slots := sv.gather.roster[:3]
	bravo_slots := sv.gather.roster[3:6]
	alpha: [3]^VTest_Client
	bravo: [3]^VTest_Client
	for i in 0 ..< 3 {
		alpha[i] = vtest_client_of(live, alpha_slots[i])
		bravo[i] = vtest_client_of(live, bravo_slots[i])
	}
	if !testing.expect(t, alpha[0] != nil && alpha[1] != nil && alpha[2] != nil && bravo[0] != nil && bravo[1] != nil && bravo[2] != nil, "the roster is among the six queued clients") do return
	for s in alpha_slots do testing.expect(t, s != spec.slot)
	for s in bravo_slots do testing.expect(t, s != spec.slot)
	testing.expect_value(t, sv.game.world.soldiers[spec.slot].team, res.Team.Spectator)

	// Vote is already a team game, though the round it will play isn't loaded yet.
	testing.expect(t, sv.gather.active && voice_team_only(sv), "a gather in Vote is team-only")
	vote_alpha := [2]^VTest_Client{alpha[1], alpha[2]}
	vtest_clear_voices(live)
	vtest_voice_deliver(sv, live, alpha[0], 14, 14, u8(spec.slot), vote_alpha[:])
	vtest_check_voice(t, live, vote_alpha[:], 14, alpha[0], 14, "gather vote")
	sender_slot := alpha[0].slot // the client whose frame was just delivered, not clients[0]
	testing.expect(t, vtest_voice_shown(&alpha[1].state, sender_slot),
		"the voting roster marks a sender as active on voice")
	vtest_pump(sv, live, 40)
	testing.expect(t, !vtest_voice_shown(&alpha[1].state, sender_slot),
		"voice activity fades from the roster after the frames stop")

	// Alpha's three all vote for pool map 0, so the unanimous vote starts the map at once.
	for c in alpha do vtest_action(c, .Vote, 0)
	for _ in 0 ..< 90 {
		vtest_pump(sv, live, 1)
		if sv.gather.phase == .Playing do break
	}
	if !testing.expect(t, sv.gather.active && sv.gather.phase == .Playing, "the map vote starts the gather map") do return
	testing.expect(t, voice_team_only(sv), "a gather map is team-only")

	// Alpha speaks: Alpha's other two hear it; Bravo and the spectator do not.
	playing_alpha := [2]^VTest_Client{alpha[0], alpha[2]}
	vtest_clear_voices(live)
	vtest_voice_deliver(sv, live, alpha[1], 15, 15, 0xEE, playing_alpha[:])
	vtest_check_voice(t, live, playing_alpha[:], 15, alpha[1], 15, "gather playing alpha")

	// Bravo speaks: only Bravo's teammates hear it.
	playing_bravo := [2]^VTest_Client{bravo[0], bravo[1]}
	vtest_clear_voices(live)
	vtest_voice_deliver(sv, live, bravo[2], 16, 16, 0xEE, playing_bravo[:])
	vtest_check_voice(t, live, playing_bravo[:], 16, bravo[2], 16, "gather playing bravo")

	// A spectator's voice reaches nobody in a team game.
	vtest_clear_voices(live)
	vtest_voice_deliver(sv, live, spec, 17, 17, 0xEE, nil)
	for c in live do vtest_expect_no_voice(t, c, 17, "gather playing spectator sender")
}

@(test)
voice_public_ctf_teams_and_lobby :: proc(t: ^testing.T) {
	vtest_enter_assets()
	testing.expect(t, net.net_init())
	defer net.net_shutdown()

	config: res.Server_Config
	sv := vtest_start_public(t, &config, VOICE_TEST_PORT_PUBLIC)
	defer free(sv)
	defer server_destroy(sv)

	names := [5]string{"VoiceAlpha1", "VoiceAlpha2", "VoiceBravo1", "VoiceBravo2", "VoiceWatcher"}
	clients: [5]^VTest_Client
	for i in 0 ..< 5 {
		c := new(VTest_Client)
		clients[i] = c
		testing.expectf(t, vtest_open(c, names[i], "", VOICE_TEST_PORT_PUBLIC), "connect %s", names[i])
	}
	defer for c in clients do free(c)
	defer for c in clients do if c.link.host != nil do net.net_close(&c.link)
	live := make([]^VTest_Client, len(clients), context.temp_allocator)
	copy(live, clients[:])
	if !testing.expect(t, vtest_wait_ready(sv, live, false), "all five connected and welcomed") do return
	a1, a2, b1, b2, spec := clients[0], clients[1], clients[2], clients[3], clients[4]

	// Teams are chosen through chat: 1 alpha, 2 bravo; the watcher stays a spectator.
	vtest_say(a1, "/team 1")
	vtest_say(a2, "/team 1")
	vtest_say(b1, "/team 2")
	vtest_say(b2, "/team 2")
	teams := [5]res.Team{.Alpha, .Alpha, .Bravo, .Bravo, .Spectator}
	if !testing.expect(t, vtest_wait_teams(sv, live, teams[:]), "four players on teams and one spectator") do return
	if _, playing := sv.game.round.phase.(game.Playing); !testing.expect(t, playing, "the public CTF round is playing") do return
	testing.expect(t, voice_team_only(sv), "a public CTF round is team-only while it plays")

	// Alpha speaks: only Alpha's other player hears it.
	only_a2 := [1]^VTest_Client{a2}
	vtest_clear_voices(live)
	vtest_voice_deliver(sv, live, a1, 31, 31, u8(spec.slot), only_a2[:])
	vtest_check_voice(t, live, only_a2[:], 31, a1, 31, "public ctf alpha")

	// Bravo speaks: only Bravo's other player hears it.
	only_b2 := [1]^VTest_Client{b2}
	vtest_clear_voices(live)
	vtest_voice_deliver(sv, live, b1, 32, 32, 0xEE, only_b2[:])
	vtest_check_voice(t, live, only_b2[:], 32, b1, 32, "public ctf bravo")

	// A spectator's voice reaches nobody in the team round.
	vtest_clear_voices(live)
	vtest_voice_deliver(sv, live, spec, 33, 33, 0xEE, nil)
	for c in live do vtest_expect_no_voice(t, c, 33, "public ctf spectator sender")

	// Malformed frames from a joined player are dropped.
	vtest_clear_voices(live)
	seen := vtest_malformed_burst(sv, live, a2)
	testing.expect(t, seen, "the server received the malformed frames")
	for c in live do vtest_expect_silent(t, c, "public ctf malformed")

	// A guest that never said Hello is denied like any other message, and relays nothing.
	guest: VTest_Raw
	testing.expect(t, net.net_connect(&guest.link, "127.0.0.1", VOICE_TEST_PORT_PUBLIC))
	defer if guest.link.host != nil do net.net_close(&guest.link)
	for _ in 0 ..< 120 {
		vtest_pump(sv, live, 1)
		vtest_raw_pump(&guest)
		if guest.connected do break
	}
	if testing.expect(t, guest.connected, "the guest connected") {
		vtest_clear_voices(live)
		gm := vtest_voice_message(34, 34)
		buf: [net.MTU]u8
		bytes := net.build(buf[:], .Voice, net.msg_voice, &gm)
		for _ in 0 ..< 120 {
			if bytes != nil && !guest.denied {
				net.net_send(guest.link.peer, .Voice, bytes)
				net.net_flush(&guest.link)
			}
			vtest_pump(sv, live, 2)
			vtest_raw_pump(&guest)
			if guest.denied do break
		}
		testing.expect(t, guest.denied, "a voice frame before Hello is denied")
		vtest_pump(sv, live, 8)
		for c in live do vtest_expect_silent(t, c, "public ctf guest")
	}

	// A deathmatch has no teams: even while its round plays, everyone joined hears it.
	sv.settings.mode = .Deathmatch
	sv.game.settings.mode = .Deathmatch
	testing.expect(t, !voice_team_only(sv), "public deathmatch is all-chat while playing")
	vtest_clear_voices(live)
	vtest_voice_deliver(sv, live, a1, 35, 35, 0xEE, live[1:])
	vtest_check_voice(t, live, live[1:], 35, a1, 35, "public deathmatch")
	sv.settings.mode = .CTF
	sv.game.settings.mode = .CTF

	// Outside a team round (the ended round before the next map) it is all-chat again,
	// spectators included.
	server_end_round(sv)
	for _ in 0 ..< 60 {
		vtest_pump(sv, live, 1)
		if _, ended := sv.game.round.phase.(game.Ended); ended do break
	}
	if _, ended := sv.game.round.phase.(game.Ended); !testing.expect(t, ended, "the public round ended") do return
	testing.expect(t, !voice_team_only(sv), "a public server outside a team round is all-chat")

	vtest_clear_voices(live)
	vtest_voice_deliver(sv, live, a1, 36, 36, 0xEE, live[1:])
	vtest_check_voice(t, live, live[1:], 36, a1, 36, "public ended")

	vtest_clear_voices(live)
	vtest_voice_deliver(sv, live, spec, 37, 37, 0xEE, live[:4])
	vtest_check_voice(t, live, live[:4], 37, spec, 37, "public ended spectator sender")
}
