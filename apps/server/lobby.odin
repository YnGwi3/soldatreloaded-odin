package server

import "core:c"
import "core:log"
import "core:time"

import game "../../core/game"
import net "../../core/network"
import "../../core/utils"

// The public lobby and the gather match workers it feeds. The public server keeps the
// 10-minute deathmatch and owns the queue. When six players queue it reserves an idle
// worker in the shared database (gather_workers/gather_assignments), saves the six
// accounts in roster order, and sends each of them a Gather_Redirect. Each worker claims
// its offered assignment, waits for exactly those six accounts to connect, then starts
// the normal gather. When the match is over it redirects the six back to the lobby.

GATHER_ASSIGNMENT_SECONDS :: 45
GATHER_WORKER_STALE_SECONDS :: 15

@(private = "file")
lobby_now :: proc() -> i64 {
	return i64(time.to_unix_seconds(time.now()))
}

// Open the shared database and the account/queue machinery without turning this into a
// gather host. The public deathmatch round and its stats keep running.
gather_lobby_init :: proc(sv: ^Server) -> bool {
	if !gather_stats_init(sv) do return false
	g := &sv.gather
	g.enabled = true
	g.lobby = true
	g.waiting_games = true // legacy public lobby: its own waiting deathmatch and SSM
	g.phase = .Idle
	g.last_phase = .Idle
	g.last_second = -1
	gather_parties_reset(g)
	ssm_reset(sv)
	log.infof("gather lobby: queue open on %s, waiting for gather workers", g.db.path)
	return true
}

// Six players and their team arrangement are ready. Save an assignment for an idle
// worker, then tell the six where to reconnect and reopen the lobby queue. False leaves
// the queue exactly as it was (a later tick retries).
gather_lobby_assign :: proc(sv: ^Server, roster: [net.GATHER_ROSTER_MAX]game.Soldier_Id, alpha_count, alpha_captain, bravo_captain: int) -> bool {
	g := &sv.gather
	if !g.lobby || g.active || g.db.conn == nil || alpha_count != GATHER_TEAM_SIZE do return false
	for i in 0 ..< GATHER_QUEUE_SIZE {
		slot := roster[i]
		if !player_present(&sv.players[slot]) do return false
		if sv.players[slot].account_id == 0 do return false
	}
	now := lobby_now()
	if !gather_db_begin(&g.db) do return false

	stmt, prepared := gdb_prepare(g.db.conn, `
		SELECT address FROM gather_workers
		WHERE state = 'idle' AND last_seen_at >= ?
		ORDER BY address LIMIT 1`)
	if !prepared || stmt == nil {
		gather_db_rollback(&g.db)
		return false
	}
	row, step_ok := false, false
	if gdb_bind_i64(stmt, 1, now - GATHER_WORKER_STALE_SECONDS) {
		row, step_ok = gdb_step(stmt)
	}
	worker_address: net.Gather_Address
	if row {
		utils.short_string_set(&worker_address, gdb_col_text(stmt, 0))
	}
	gdb_finalize(stmt)
	if !step_ok || !row {
		gather_db_rollback(&g.db)
		return false
	}

	mask := (u32(1) << uint(alpha_captain)) | (u32(1) << uint(bravo_captain))
	ins, ins_ok := gdb_prepare(g.db.conn, `
		INSERT INTO gather_assignments
			(worker_address, state, created_at, expires_at,
			 account0, account1, account2, account3, account4, account5, captain_mask)
		VALUES (?, 'offered', ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
	if !ins_ok || ins == nil {
		gather_db_rollback(&g.db)
		return false
	}
	good := gdb_bind_text(ins, 1, utils.short_string_text(&worker_address)) &&
		gdb_bind_i64(ins, 2, now) &&
		gdb_bind_i64(ins, 3, now + GATHER_ASSIGNMENT_SECONDS)
	for i in 0 ..< GATHER_QUEUE_SIZE {
		if good do good = gdb_bind_i64(ins, c.int(4 + i), sv.players[roster[i]].account_id)
	}
	if good do good = gdb_bind_i64(ins, 10, i64(mask))
	if good do _, good = gdb_step(ins)
	gdb_finalize(ins)
	if !good {
		gather_db_rollback(&g.db)
		return false
	}
	assignment_id := gdb_last_id(g.db.conn)

	upd, upd_ok := gdb_prepare(g.db.conn, `
		UPDATE gather_workers SET state = 'reserved', assignment_id = ?
		WHERE address = ? AND state = 'idle'`)
	if !upd_ok || upd == nil {
		gather_db_rollback(&g.db)
		return false
	}
	good = gdb_bind_i64(upd, 1, assignment_id) &&
		gdb_bind_text(upd, 2, utils.short_string_text(&worker_address))
	if good do _, good = gdb_step(upd)
	changed := sqlite3_changes(g.db.conn) if good else 0
	gdb_finalize(upd)
	if !good || changed != 1 {
		gather_db_rollback(&g.db)
		return false
	}
	if !gather_db_commit(&g.db) do return false

	for i in 0 ..< GATHER_QUEUE_SIZE {
		slot := roster[i]
		sv.players[slot].gather_queued = false
		g.lobby_redirecting[slot] = true
	}
	gather_lobby_send_redirect(sv, roster, worker_address, "The gather is starting on another server. Reconnecting...")
	g.queue_count = 0
	gather_queue_reset_mode(g)
	gather_parties_reset(g)
	g.lobby_wait_told = false
	g.dirty = true
	log.infof("gather lobby: sent gather #%d to %s", assignment_id, utils.short_string_text(&worker_address))
	return true
}

// A direct message to the six players named by roster (joined players only).
@(private = "file")
gather_lobby_send_redirect :: proc(sv: ^Server, roster: [net.GATHER_ROSTER_MAX]game.Soldier_Id, address: net.Gather_Address, note: string) {
	m: net.Msg_Gather_Redirect
	m.address = address
	utils.short_string_set(&m.note, note)
	for i in 0 ..< GATHER_QUEUE_SIZE {
		player := &sv.players[roster[i]]
		if !player.joined || player.peer == nil do continue
		server_send_message(sv, player.peer, .Gather_Redirect, net.msg_gather_redirect, &m)
	}
}

// Send every connected account in the current assignment back to the lobby.
@(private = "file")
gather_worker_send_home :: proc(sv: ^Server, note: string) {
	g := &sv.gather
	if g.lobby_address == "" do return
	address: net.Gather_Address
	utils.short_string_set(&address, g.lobby_address)
	for &player in sv.players {
		if !player.joined || player.account_id == 0 do continue
		member := false
		for i in 0 ..< GATHER_QUEUE_SIZE do if g.assignment_accounts[i] == player.account_id do member = true
		if !member do continue
		m: net.Msg_Gather_Redirect
		m.address = address
		utils.short_string_set(&m.note, note)
		server_send_message(sv, player.peer, .Gather_Redirect, net.msg_gather_redirect, &m)
	}
}

// One tick of a worker: heartbeat, claim an offered assignment, and start it once all six
// assigned accounts are connected. Expired unstarted assignments go back to the lobby.
gather_worker_tick :: proc(sv: ^Server) {
	g := &sv.gather
	if !g.worker do return
	now := lobby_now()
	if now >= g.worker_seen_at {
		g.worker_seen_at = now + 1
		gather_worker_heartbeat(sv, now)
		if g.assignment_id == 0 && !g.active do gather_worker_poll(sv)
	}
	if g.assignment_id == 0 || g.active do return
	if now >= g.assignment_expires_at {
		gather_worker_assignment_end(sv, "expired", "The gather could not start. Returning to the public lobby.")
		return
	}
	gather_worker_try_launch(sv)
}

@(private = "file")
gather_worker_heartbeat :: proc(sv: ^Server, now: i64) {
	g := &sv.gather
	stmt, prepared := gdb_prepare(g.db.conn, `
		INSERT INTO gather_workers (address, state, assignment_id, last_seen_at)
		VALUES (?, 'idle', 0, ?)
		ON CONFLICT(address) DO UPDATE SET last_seen_at = excluded.last_seen_at`)
	if !prepared || stmt == nil do return
	defer gdb_finalize(stmt)
	good := gdb_bind_text(stmt, 1, g.worker_address) && gdb_bind_i64(stmt, 2, now)
	if good do _, good = gdb_step(stmt)
	if !good do log.error("gather worker: the heartbeat couldn't be saved")
}

// Register this worker as idle and cancel any assignment left over from a previous run.
gather_worker_register :: proc(sv: ^Server) -> bool {
	g := &sv.gather
	if !g.worker || g.worker_address == "" do return false
	now := lobby_now()
	stmt, prepared := gdb_prepare(g.db.conn, `
		UPDATE gather_assignments SET state = 'expired'
		WHERE worker_address = ? AND state IN ('offered', 'claimed', 'active')`)
	if !prepared || stmt == nil do return false
	good := gdb_bind_text(stmt, 1, g.worker_address)
	if good do _, good = gdb_step(stmt)
	gdb_finalize(stmt)
	if !good do return false
	stmt, prepared = gdb_prepare(g.db.conn, `
		INSERT INTO gather_workers (address, state, assignment_id, last_seen_at)
		VALUES (?, 'idle', 0, ?)
		ON CONFLICT(address) DO UPDATE SET
			state = 'idle', assignment_id = 0, last_seen_at = excluded.last_seen_at`)
	if !prepared || stmt == nil do return false
	good = gdb_bind_text(stmt, 1, g.worker_address) && gdb_bind_i64(stmt, 2, now)
	if good do _, good = gdb_step(stmt)
	gdb_finalize(stmt)
	if good do g.worker_seen_at = now
	if good do log.infof("gather worker: %s waiting for a lobby assignment", g.worker_address)
	return good
}

// Claim the oldest offered assignment for this worker.
@(private = "file")
gather_worker_poll :: proc(sv: ^Server) -> bool {
	g := &sv.gather
	stmt, prepared := gdb_prepare(g.db.conn, `
		SELECT id, account0, account1, account2, account3, account4, account5, captain_mask, expires_at
		FROM gather_assignments
		WHERE worker_address = ? AND state = 'offered'
		ORDER BY id LIMIT 1`)
	if !prepared || stmt == nil do return false
	good := gdb_bind_text(stmt, 1, g.worker_address)
	row, step_ok := false, false
	if good do row, step_ok = gdb_step(stmt)
	if !step_ok || !row {
		gdb_finalize(stmt)
		return false
	}
	id := gdb_col_i64(stmt, 0)
	accounts: [GATHER_QUEUE_SIZE]i64
	for i in 0 ..< GATHER_QUEUE_SIZE do accounts[i] = gdb_col_i64(stmt, c.int(1 + i))
	mask := u32(gdb_col_i64(stmt, 7))
	expires_at := gdb_col_i64(stmt, 8)
	gdb_finalize(stmt)
	now := lobby_now()
	if expires_at <= now {
		lobby_set_assignment_state(g, id, "expired")
		lobby_set_worker_idle(g)
		return false
	}
	stmt, prepared = gdb_prepare(g.db.conn, `
		UPDATE gather_assignments SET state = 'claimed'
		WHERE id = ? AND state = 'offered'`)
	if !prepared || stmt == nil do return false
	good = gdb_bind_i64(stmt, 1, id)
	if good do _, good = gdb_step(stmt)
	gdb_finalize(stmt)
	if !good || sqlite3_changes(g.db.conn) != 1 do return false

	g.assignment_id = id
	g.assignment_accounts = accounts
	g.assignment_captain_mask = mask
	g.assignment_expires_at = expires_at
	log.infof("gather worker: claimed assignment #%d", id)
	return true
}

lobby_set_assignment_state :: proc(g: ^Gather, id: i64, state: string) {
	stmt, prepared := gdb_prepare(g.db.conn, `UPDATE gather_assignments SET state = ? WHERE id = ?`)
	if !prepared || stmt == nil do return
	defer gdb_finalize(stmt)
	if !gdb_bind_text(stmt, 1, state) || !gdb_bind_i64(stmt, 2, id) do return
	_, _ = gdb_step(stmt)
}

lobby_set_worker_idle :: proc(g: ^Gather) {
	stmt, prepared := gdb_prepare(g.db.conn, `
		UPDATE gather_workers SET state = 'idle', assignment_id = 0 WHERE address = ?`)
	if !prepared || stmt == nil do return
	defer gdb_finalize(stmt)
	if !gdb_bind_text(stmt, 1, g.worker_address) do return
	_, _ = gdb_step(stmt)
}

// A stopping worker must not be picked up by the lobby before its process is gone: zero
// its heartbeat so the lobby's freshness test ignores it.
lobby_set_worker_offline :: proc(g: ^Gather) {
	stmt, prepared := gdb_prepare(g.db.conn, `
		UPDATE gather_workers SET state = 'idle', assignment_id = 0, last_seen_at = 0
		WHERE address = ?`)
	if !prepared || stmt == nil do return
	defer gdb_finalize(stmt)
	if !gdb_bind_text(stmt, 1, g.worker_address) do return
	_, _ = gdb_step(stmt)
}

// All six assigned accounts are connected: build the roster in assignment order and
// launch the normal gather with the teams/captains the lobby chose.
@(private = "file")
gather_worker_try_launch :: proc(sv: ^Server) {
	g := &sv.gather
	if g.active || g.assignment_id == 0 do return
	roster: [net.GATHER_ROSTER_MAX]game.Soldier_Id
	for i in 0 ..< GATHER_QUEUE_SIZE {
		account_id := g.assignment_accounts[i]
		found := false
		for &player, slot in sv.players {
			if player.joined && player.account_id == account_id {
				roster[i] = game.Soldier_Id(slot)
				found = true
				break
			}
		}
		if !found do return
	}
	alpha_captain, bravo_captain := -1, -1
	for i in 0 ..< GATHER_QUEUE_SIZE {
		if g.assignment_captain_mask & (u32(1) << uint(i)) == 0 do continue
		if i < GATHER_TEAM_SIZE {
			alpha_captain = i
		} else {
			bravo_captain = i
		}
	}
	if alpha_captain < 0 {
		for i in 0 ..< GATHER_TEAM_SIZE {
			if alpha_captain < 0 || sv.players[roster[i]].mmr > sv.players[roster[alpha_captain]].mmr do alpha_captain = i
		}
	}
	if bravo_captain < 0 {
		for i in GATHER_TEAM_SIZE ..< GATHER_QUEUE_SIZE {
			if bravo_captain < 0 || sv.players[roster[i]].mmr > sv.players[roster[bravo_captain]].mmr do bravo_captain = i
		}
	}
	if !gather_launch_match(sv, roster, GATHER_TEAM_SIZE, alpha_captain, bravo_captain) {
		log.errorf("gather worker: assignment #%d couldn't start", g.assignment_id)
		gather_worker_assignment_end(sv, "cancelled", "The gather could not start. Returning to the public lobby.")
		return
	}
	lobby_set_assignment_state(g, g.assignment_id, "active")
	stmt, prepared := gdb_prepare(g.db.conn, `
		UPDATE gather_workers SET state = 'playing', assignment_id = ? WHERE address = ?`)
	if prepared && stmt != nil {
		if gdb_bind_i64(stmt, 1, g.assignment_id) && gdb_bind_text(stmt, 2, g.worker_address) {
			_, _ = gdb_step(stmt)
		}
		gdb_finalize(stmt)
	}
	log.infof("gather worker: assignment #%d started gather #%d", g.assignment_id, g.match_id)
}

// The assignment is over, or never started: send its connected players back to the lobby
// and make this worker idle again. `state` is the gather_assignments state to record.
gather_worker_assignment_end :: proc(sv: ^Server, state, note: string) {
	g := &sv.gather
	if !g.worker || g.assignment_id == 0 do return
	gather_worker_send_home(sv, note)
	lobby_set_assignment_state(g, g.assignment_id, state)
	lobby_set_worker_idle(g)
	g.assignment_id = 0
	g.assignment_accounts = {}
	g.assignment_captain_mask = 0
	g.assignment_expires_at = 0
}

@(private = "file")
lobby_is_worker_available :: proc(g: ^Gather) -> bool {
	now := lobby_now()
	stmt, prepared := gdb_prepare(g.db.conn, `
		SELECT COUNT(*) FROM gather_workers
		WHERE state = 'idle' AND last_seen_at >= ?`)
	if !prepared || stmt == nil do return false
	defer gdb_finalize(stmt)
	if !gdb_bind_i64(stmt, 1, now - GATHER_WORKER_STALE_SECONDS) do return false
	row, ok := gdb_step(stmt)
	return row && ok && gdb_col_i64(stmt, 0) > 0
}

// Expire offers nobody claimed in time. A live worker also expires its own copy and
// returns its waiting players; the row is only bookkeeping here.
@(private = "file")
lobby_expire_assignments :: proc(g: ^Gather, now: i64) {
	stmt, prepared := gdb_prepare(g.db.conn, `
		UPDATE gather_assignments SET state = 'expired'
		WHERE state IN ('offered', 'claimed') AND expires_at <= ?`)
	if !prepared || stmt == nil do return
	defer gdb_finalize(stmt)
	if !gdb_bind_i64(stmt, 1, now) do return
	_, _ = gdb_step(stmt)
}

// Once a second the lobby expires stale offers and retries a full public queue.
gather_lobby_tick :: proc(sv: ^Server) {
	g := &sv.gather
	now := lobby_now()
	if g.phase == .Accept {
		if i64(sv.ticks) >= i64(g.accept_deadline) do gather_accept_timeout(sv)
		return
	}
	if now < g.lobby_retry_at do return
	g.lobby_retry_at = now + 1
	lobby_expire_assignments(g, now)
	if g.queue_count == GATHER_QUEUE_SIZE && g.queue_kind == .Open && g.phase == .Idle && !g.active {
		if gather_lobby_assign_available(sv) {
			gather_start_match(sv)
		} else if !g.lobby_wait_told {
			g.lobby_wait_told = true
			gather_say(sv, "No gather server is free right now; the gather starts as soon as one is.")
		}
	} else if g.queue_count != GATHER_QUEUE_SIZE {
		g.lobby_wait_told = false
	}
}

// Whether start_match is worth trying; it still rechecks the same conditions.
gather_lobby_assign_available :: proc(sv: ^Server) -> bool {
	return lobby_is_worker_available(&sv.gather)
}

// A worker must only let in its assigned accounts. Before a match starts, a late claim
// expires its offer; once the match is active, that 45-second pre-start deadline no
// longer applies, or a reconnect a minute into the match would void the live gather.
// This both stops strangers joining a reserved worker and lets a redirect's Hello claim
// an offer before the next worker tick.
gather_worker_login_allowed :: proc(sv: ^Server, account_id: i64) -> bool {
	g := &sv.gather
	if !g.worker do return true
	if account_id == 0 do return false
	if g.assignment_id == 0 do gather_worker_poll(sv)
	if g.assignment_id == 0 do return false
	if !g.active {
		now := lobby_now()
		if now >= g.assignment_expires_at {
			gather_worker_assignment_end(sv, "expired", "The gather could not start. Returning to the public lobby.")
			return false
		}
	}
	for i in 0 ..< GATHER_QUEUE_SIZE {
		if g.assignment_accounts[i] == account_id do return true
	}
	return false
}

// A player connecting to the public lobby who is still in an active gather assignment
// (including an offer/claim not yet started) is sent straight back to that worker:
// clicking JOIN PUBLIC GATHER after a disconnect reclaims the reserved seat.
gather_lobby_reconnect_redirect :: proc(sv: ^Server, account_id: i64) -> (address: net.Gather_Address, ok: bool) {
	g := &sv.gather
	if !g.lobby || g.db.conn == nil || account_id == 0 do return
	now := lobby_now()
	stmt, prepared := gdb_prepare(g.db.conn, `
		SELECT ga.worker_address FROM gather_assignments ga
		JOIN gather_workers gw ON gw.address = ga.worker_address
		WHERE (ga.state = 'active' OR (ga.state IN ('offered', 'claimed') AND ga.expires_at > ?))
		  AND gw.last_seen_at >= ?
		  AND (ga.account0 = ? OR ga.account1 = ? OR ga.account2 = ? OR ga.account3 = ? OR ga.account4 = ? OR ga.account5 = ?)
		ORDER BY ga.id DESC LIMIT 1`)
	if !prepared || stmt == nil do return
	good := gdb_bind_i64(stmt, 1, now) &&
		gdb_bind_i64(stmt, 2, now - GATHER_WORKER_STALE_SECONDS)
	for i in 0 ..< GATHER_QUEUE_SIZE {
		if good do good = gdb_bind_i64(stmt, c.int(3 + i), account_id)
	}
	row, step_ok := false, false
	if good do row, step_ok = gdb_step(stmt)
	if row && step_ok {
		utils.short_string_set(&address, gdb_col_text(stmt, 0))
		ok = true
	}
	gdb_finalize(stmt)
	return
}

// Called by gather_reset_idle when a worker's match has finished (or was aborted).
// Sends the six back to the public lobby and makes the worker available again.// Called by gather_reset_idle when a worker's match has finished (or was aborted).
// Sends the six back to the public lobby and makes the worker available again.
gather_worker_match_end :: proc(sv: ^Server) {
	g := &sv.gather
	if !g.worker || g.assignment_id == 0 do return
	gather_worker_assignment_end(sv, "done", "The gather has ended. Returning to the public lobby.")
}
