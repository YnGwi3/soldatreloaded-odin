package server

import "core:fmt"
import "core:strings"

import "../../core/game"
import net "../../core/network"
import "../../core/utils"

// The gather server's social side: reading the shared platform tables (friends, clans and
// clan members) for friend/clan chat and the clan/friend gather queues. The platform owns
// the tables (platform/internal/store/schema.sql; the gather schema copies them): one
// friends row per direction, one clan per account in clan_members, clans by id.

Social_Clan :: struct {
	id:   i64,
	name: string, // in the temp allocator
}

// The clan an account is in, if any.
social_account_clan :: proc(db: ^Gather_DB, account_id: i64) -> (clan: Social_Clan, ok: bool) {
	if db.conn == nil || account_id == 0 do return
	stmt := gdb_prepare(db.conn, `
		SELECT c.id, c.name FROM clan_members m JOIN clans c ON c.id = m.clan_id
		WHERE m.account_id = ? LIMIT 1`) or_return
	defer gdb_finalize(stmt)
	if !gdb_bind_i64(stmt, 1, account_id) do return
	row, good := gdb_step(stmt)
	if !good || !row do return
	clan = {id = gdb_col_i64(stmt, 0), name = gdb_col_text(stmt, 1)}
	return clan, true
}

// The id of the clan an account is in, if any.
social_account_clan_id :: proc(db: ^Gather_DB, account_id: i64) -> (clan_id: i64, ok: bool) {
	if db.conn == nil || account_id == 0 do return
	stmt := gdb_prepare(db.conn, `SELECT clan_id FROM clan_members WHERE account_id = ? LIMIT 1`) or_return
	defer gdb_finalize(stmt)
	if !gdb_bind_i64(stmt, 1, account_id) do return
	row, good := gdb_step(stmt)
	if !good || !row do return
	return gdb_col_i64(stmt, 0), true
}

// Whether the account has at least one friend (either direction, so an old or one-sided
// row still counts).
social_account_has_friends :: proc(db: ^Gather_DB, account_id: i64) -> bool {
	if db.conn == nil || account_id == 0 do return false
	stmt := gdb_prepare(db.conn, `
		SELECT 1 FROM friends
		WHERE account_id = ? OR friend_account_id = ?
		LIMIT 1`) or_return
	defer gdb_finalize(stmt)
	if !gdb_bind_i64(stmt, 1, account_id) || !gdb_bind_i64(stmt, 2, account_id) do return false
	row, good := gdb_step(stmt)
	return good && row
}

// Whether two accounts are friends (either direction).
social_accounts_friends :: proc(db: ^Gather_DB, a, b: i64) -> bool {
	if db.conn == nil || a == 0 || b == 0 || a == b do return false
	stmt := gdb_prepare(db.conn, `
		SELECT 1 FROM friends
		WHERE (account_id = ? AND friend_account_id = ?)
		   OR (account_id = ? AND friend_account_id = ?)
		LIMIT 1`) or_return
	defer gdb_finalize(stmt)
	if !gdb_bind_i64(stmt, 1, a) || !gdb_bind_i64(stmt, 2, b) ||
	   !gdb_bind_i64(stmt, 3, b) || !gdb_bind_i64(stmt, 4, a) {
		return false
	}
	row, good := gdb_step(stmt)
	return good && row
}

// Friends and clan chat need the gather server's database and a signed-in account. A guest
// on a public server, or a server without the gather database, gets this refusal.
@(private = "file")
social_chat_ready :: proc(sv: ^Server, player: ^Player) -> bool {
	return sv.gather.enabled && sv.gather.db.conn != nil && player.account_id != 0
}

// A player-coloured chat line to one player, held with the rest if a script is hearing the
// player's line (chat_hold / chat_release). `m.slot` is the sender, so the receiver colours
// it as that player.
@(private = "file")
social_deliver :: proc(sv: ^Server, slot: game.Soldier_Id, m: ^net.Msg_Chat) {
	if int(slot) >= MAX_PLAYERS || !sv.players[slot].joined do return
	if sv.chat_hold {
		append(&sv.chat_held, Held_Chat{to = slot, m = m^})
		return
	}
	net.net_send_message(sv.players[slot].peer, .Chat, net.msg_chat, m)
}

// /f <message> and /friends <message>: to every online friend, and echoed to the sender.
// Only online recipients and the sender see it; the line is player-coloured (the sender's
// slot and name) with the text prefixed "[friends] ".
social_friends_chat :: proc(sv: ^Server, slot: game.Soldier_Id, rest: string) {
	player := &sv.players[slot]
	if !social_chat_ready(sv, player) {
		tell(sv, slot, "Friends chat is only available on the gather server.")
		return
	}
	message := strings.trim_space(rest)
	if message == "" {
		tell(sv, slot, "Usage: /f <message> (or /friends <message>)")
		return
	}
	m := net.Msg_Chat{slot = slot, name = player.name}
	utils.short_string_set(&m.text, fmt.tprintf("[friends] %s", message))
	social_deliver(sv, slot, &m)
	recipients := 0
	for &other, i in sv.players {
		if !other.joined || other.account_id == 0 || other.account_id == player.account_id do continue
		if !social_accounts_friends(&sv.gather.db, player.account_id, other.account_id) do continue
		social_deliver(sv, game.Soldier_Id(i), &m)
		recipients += 1
	}
	if recipients == 0 do tell(sv, slot, "None of your friends are online.")
}

// /c <message> and /clan <message>: to every online clan member, and echoed to the sender.
// Only online clan members and the sender see it; the line is player-coloured (the
// sender's slot and name) with the text prefixed "[clan] ".
social_clan_chat :: proc(sv: ^Server, slot: game.Soldier_Id, rest: string) {
	player := &sv.players[slot]
	if !social_chat_ready(sv, player) {
		tell(sv, slot, "Clan chat is only available on the gather server.")
		return
	}
	message := strings.trim_space(rest)
	if message == "" {
		tell(sv, slot, "Usage: /c <message> (or /clan <message>)")
		return
	}
	clan_id, in_clan := social_account_clan_id(&sv.gather.db, player.account_id)
	if !in_clan {
		tell(sv, slot, "You are not in a clan.")
		return
	}
	m := net.Msg_Chat{slot = slot, name = player.name}
	utils.short_string_set(&m.text, fmt.tprintf("[clan] %s", message))
	social_deliver(sv, slot, &m)
	recipients := 0
	for &other, i in sv.players {
		if !other.joined || other.account_id == 0 || other.account_id == player.account_id do continue
		other_clan, has_clan := social_account_clan_id(&sv.gather.db, other.account_id)
		if !has_clan || other_clan != clan_id do continue
		social_deliver(sv, game.Soldier_Id(i), &m)
		recipients += 1
	}
	if recipients == 0 do tell(sv, slot, "No other clan members are online.")
}
