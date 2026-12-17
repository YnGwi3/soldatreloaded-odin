package server

import "core:fmt"
import "core:log"
import "core:strings"
import "core:time"

import "../../core/game"
import net "../../core/network"
import "../../core/utils"

// The gather server's social side: reading the shared platform tables (friends, clans,
// clan members, profiles and social_messages) for friend/faction/clan/DM chat and the
// clan/friend gather queues. The platform owns the tables (platform/internal/store/schema.sql;
// the gather schema copies them): one friends row per direction, one clan per account in
// clan_members, clans by id.
//
// Faction, clan and DM chat all live in `social_messages` so the in-game chat and the
// website/menu Social page see the same conversation. A command inserts a row; every server
// tick polls the rows after the last one it delivered and sends each to the online players
// who may see it as an ordinary `.Chat` line. Friend chat (`/f`) is still a direct
// broadcast to online friends and is not stored.

Social_Clan :: struct {
	id:   i64,
	name: string, // in the temp allocator
}

// How many new social_messages rows one tick delivers at most; the rest wait for the next.
SOCIAL_POLL_BATCH :: 100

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

// The faction an account has chosen, or "" when it has chosen none (or has no profile row).
// True when a profile row exists.
social_account_faction :: proc(db: ^Gather_DB, account_id: i64) -> (faction: string, ok: bool) {
	if db.conn == nil || account_id == 0 do return
	stmt := gdb_prepare(db.conn, `SELECT faction FROM account_profiles WHERE account_id = ? LIMIT 1`) or_return
	defer gdb_finalize(stmt)
	if !gdb_bind_i64(stmt, 1, account_id) do return
	row, good := gdb_step(stmt)
	if !good || !row do return
	return gdb_col_text(stmt, 0), true
}

// The account's username (for an offline sender's chat line). Empty if it isn't there.
social_account_username :: proc(db: ^Gather_DB, account_id: i64) -> (username: string, ok: bool) {
	if db.conn == nil || account_id == 0 do return
	stmt := gdb_prepare(db.conn, `SELECT username FROM accounts WHERE id = ? LIMIT 1`) or_return
	defer gdb_finalize(stmt)
	if !gdb_bind_i64(stmt, 1, account_id) do return
	row, good := gdb_step(stmt)
	if !good || !row do return
	return gdb_col_text(stmt, 0), true
}

// An account found by username, case-insensitively (accounts.username is NOCASE).
social_account_by_username :: proc(db: ^Gather_DB, username: string) -> (account_id: i64, name: string, ok: bool) {
	if db.conn == nil || username == "" do return
	stmt := gdb_prepare(db.conn, `SELECT id, username FROM accounts WHERE username = ? COLLATE NOCASE LIMIT 1`) or_return
	defer gdb_finalize(stmt)
	if !gdb_bind_text(stmt, 1, username) do return
	row, good := gdb_step(stmt)
	if !good || !row do return
	return gdb_col_i64(stmt, 0), gdb_col_text(stmt, 1), true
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

// The highest social_messages id, to start the poll cursor after old rows so messages
// that came before this server started aren't replayed.
social_max_id :: proc(db: ^Gather_DB) -> (last_id: i64, ok: bool) {
	if db.conn == nil do return
	stmt := gdb_prepare(db.conn, `SELECT COALESCE(MAX(id), 0) FROM social_messages`) or_return
	defer gdb_finalize(stmt)
	row, good := gdb_step(stmt)
	if !good || !row do return
	return gdb_col_i64(stmt, 0), true
}

// Insert one social message row. `clan_id` and `target_id` are NULL when 0; `faction` is
// "" outside the faction channel. True with the new id.
social_insert_message :: proc(db: ^Gather_DB, channel, faction: string, clan_id, sender_id, target_id: i64, text: string) -> (id: i64, ok: bool) {
	if db.conn == nil || sender_id == 0 || text == "" do return
	stmt := gdb_prepare(db.conn, `
		INSERT INTO social_messages (channel, faction, clan_id, sender_account_id, target_account_id, text, created_at)
		VALUES (?, ?, ?, ?, ?, ?, ?)`) or_return
	defer gdb_finalize(stmt)
	now := i64(time.to_unix_seconds(time.now()))
	good := gdb_bind_text(stmt, 1, channel) && gdb_bind_text(stmt, 2, faction)
	if good {
		if clan_id != 0 {
			good = gdb_bind_i64(stmt, 3, clan_id)
		} else {
			good = gdb_bind_null(stmt, 3)
		}
	}
	if good do good = gdb_bind_i64(stmt, 4, sender_id)
	if good {
		if target_id != 0 {
			good = gdb_bind_i64(stmt, 5, target_id)
		} else {
			good = gdb_bind_null(stmt, 5)
		}
	}
	if good do good = gdb_bind_text(stmt, 6, text) && gdb_bind_i64(stmt, 7, now)
	if good do _, good = gdb_step(stmt)
	if !good do return
	return gdb_last_id(db.conn), true
}

// Friends and social chat need the gather server's database and a signed-in account. A
// guest on a public server, or a server without the gather database, gets this refusal.
@(private = "file")
social_chat_ready :: proc(sv: ^Server, player: ^Player) -> bool {
	return sv.gather.enabled && sv.gather.db.conn != nil && player.account_id != 0
}

// A player-coloured chat line to one player, held with the rest if a script is hearing the
// player's line (chat_hold / chat_release). `m.slot` is the sender, so the receiver colours
// it as that player; a nil slot is a server line.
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
// Friend chat is direct and not stored in social_messages (it is not a platform DM); only
// online friends and the sender see it, player-coloured (the sender's slot and name) with
// the text prefixed "[friends] ".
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

// /c <message> and /clan <message>: stored as a clan social_messages row and delivered by
// the poll to the online members of the sender's clan (the sender's echo included). A
// player without a clan is refused; with no other clan member online the sender is told
// the message stays for them to read on the Social page.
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
	others := 0
	for &other in sv.players {
		if !other.joined || other.account_id == 0 || other.account_id == player.account_id do continue
		other_clan, has_clan := social_account_clan_id(&sv.gather.db, other.account_id)
		if has_clan && other_clan == clan_id do others += 1
	}
	if _, sent := social_insert_message(&sv.gather.db, "clan", "", clan_id, player.account_id, 0, message); !sent {
		tell(sv, slot, "Clan chat couldn't be sent.")
		return
	}
	if others == 0 do tell(sv, slot, "No other clan members are online.")
}

// /faction <message> and /fa <message>: stored as a faction social_messages row and
// delivered by the poll to the online players of the sender's chosen faction (including
// the sender). A player who hasn't chosen a faction is refused.
social_faction_chat :: proc(sv: ^Server, slot: game.Soldier_Id, rest: string) {
	player := &sv.players[slot]
	if !social_chat_ready(sv, player) {
		tell(sv, slot, "Faction chat is only available on the gather server.")
		return
	}
	message := strings.trim_space(rest)
	if message == "" {
		tell(sv, slot, "Usage: /faction <message> (or /fa <message>)")
		return
	}
	faction, has_profile := social_account_faction(&sv.gather.db, player.account_id)
	if !has_profile || faction == "" {
		tell(sv, slot, "Choose a faction on the Social page before using faction chat.")
		return
	}
	if _, sent := social_insert_message(&sv.gather.db, "faction", faction, 0, player.account_id, 0, message); !sent {
		tell(sv, slot, "Faction chat couldn't be sent.")
		return
	}
}

// /w <username> <message> (or /pm, /msg): a direct message to a friend, stored as a DM
// social_messages row and delivered by the poll to the target and the sender's echo. The
// target is found by username in any case; self, unknown accounts, non-friends and an
// empty target or message are refused with a clear word. An offline target still gets the
// row, to read on the Social page. (/dm stays the waiting-room deathmatch toggle.)
social_dm_chat :: proc(sv: ^Server, slot: game.Soldier_Id, rest: string) {
	player := &sv.players[slot]
	if !social_chat_ready(sv, player) {
		tell(sv, slot, "Direct messages are only available on the gather server.")
		return
	}
	username, message_rest := next_word(rest)
	message := strings.trim_space(message_rest)
	if username == "" || message == "" {
		tell(sv, slot, "Usage: /w <username> <message> (or /pm, /msg)")
		return
	}
	target_id, target_name, found := social_account_by_username(&sv.gather.db, username)
	if !found {
		tell(sv, slot, fmt.tprintf("No account named %s.", username))
		return
	}
	if target_id == player.account_id {
		tell(sv, slot, "You can't send a direct message to yourself.")
		return
	}
	if !social_accounts_friends(&sv.gather.db, player.account_id, target_id) {
		tell(sv, slot, fmt.tprintf("%s isn't on your friends list.", target_name))
		return
	}
	if _, sent := social_insert_message(&sv.gather.db, "dm", "", 0, player.account_id, target_id, message); !sent {
		tell(sv, slot, "The direct message couldn't be sent.")
	}
}

// A social_messages row read for delivery. Its strings are in the temp allocator.
@(private = "file")
Social_Row :: struct {
	id:        i64,
	channel:   string,
	faction:   string,
	clan_id:   i64,
	sender_id: i64,
	target_id: i64,
	text:      string,
}

// An online signed-in player's social visibility: the current faction and clan the poll
// matches a row against.
@(private = "file")
Social_Online :: struct {
	slot:       game.Soldier_Id,
	account_id: i64,
	faction:    string,
	clan_id:    i64,
}

// Deliver new social_messages rows (id above social_last_id) once. One batch of at most
// SOCIAL_POLL_BATCH a tick; the cursor advances before delivery so a row is never replayed
// by this server. A faction row goes to online players whose current profile faction
// matches, a clan row to online members of its clan, a DM to its target and the sender;
// unrelated players get nothing. The sender online is a player-coloured line with the
// channel prefix; an offline sender (menu-origin message) is a server `.Game` line with
// the sender's username, e.g. "[faction] Alice: hello".
social_poll :: proc(sv: ^Server) {
	g := &sv.gather
	if g.db.conn == nil do return
	rows: [SOCIAL_POLL_BATCH]Social_Row
	count := 0
	stmt, prepared := gdb_prepare(g.db.conn, `
		SELECT id, channel, faction, clan_id, sender_account_id, target_account_id, text
		FROM social_messages
		WHERE id > ?
		ORDER BY id ASC
		LIMIT ?`)
	if !prepared || stmt == nil do return
	defer gdb_finalize(stmt)
	if !gdb_bind_i64(stmt, 1, g.social_last_id) || !gdb_bind_i64(stmt, 2, SOCIAL_POLL_BATCH) do return
	for count < SOCIAL_POLL_BATCH {
		row, good := gdb_step(stmt)
		if !good do return
		if !row do break
		rows[count] = {
			id        = gdb_col_i64(stmt, 0),
			channel   = gdb_col_text(stmt, 1),
			faction   = gdb_col_text(stmt, 2),
			clan_id   = gdb_col_i64(stmt, 3),
			sender_id = gdb_col_i64(stmt, 4),
			target_id = gdb_col_i64(stmt, 5),
			text      = gdb_col_text(stmt, 6),
		}
		count += 1
	}
	if count == 0 do return
	if rows[count - 1].id > g.social_last_id do g.social_last_id = rows[count - 1].id

	// The online players' current visibility, read once for the batch.
	online: [MAX_PLAYERS]Social_Online
	online_count := 0
	for &player, i in sv.players {
		if !player.joined || player.account_id == 0 do continue
		faction, _ := social_account_faction(&g.db, player.account_id)
		clan_id, has_clan := social_account_clan_id(&g.db, player.account_id)
		if !has_clan do clan_id = 0
		online[online_count] = {
			slot       = game.Soldier_Id(i),
			account_id = player.account_id,
			faction    = faction,
			clan_id    = clan_id,
		}
		online_count += 1
	}

	for ri in 0 ..< count {
		r := rows[ri]
		prefix: string
		switch r.channel {
		case "faction": prefix = "[faction] "
		case "clan":    prefix = "[clan] "
		case "dm":      prefix = "[DM] "
		case:           continue
		}

		sender_slot: game.Soldier_Id
		sender_online := false
		for oi in 0 ..< online_count {
			if online[oi].account_id == r.sender_id {
				sender_slot = online[oi].slot
				sender_online = true
				break
			}
		}

		recipients: [MAX_PLAYERS]game.Soldier_Id
		n := 0
		switch r.channel {
		case "faction":
			if r.faction != "" {
				for oi in 0 ..< online_count {
					if online[oi].faction != r.faction do continue
					recipients[n] = online[oi].slot
					n += 1
				}
			}
		case "clan":
			if r.clan_id != 0 {
				for oi in 0 ..< online_count {
					if online[oi].clan_id != r.clan_id || online[oi].clan_id == 0 do continue
					recipients[n] = online[oi].slot
					n += 1
				}
			}
		case "dm":
			if sender_online {
				recipients[n] = sender_slot
				n += 1
			}
			if r.target_id != 0 {
				for oi in 0 ..< online_count {
					if online[oi].account_id != r.target_id do continue
					if sender_online && online[oi].slot == sender_slot do break
					recipients[n] = online[oi].slot
					n += 1
					break
				}
			}
		case:
		}
		if n == 0 do continue

		m: net.Msg_Chat
		if sender_online {
			m.slot = sender_slot
			m.name = sv.players[sender_slot].name
			utils.short_string_set(&m.text, fmt.tprintf("%s%s", prefix, r.text))
		} else {
			sender_name, _ := social_account_username(&g.db, r.sender_id)
			if sender_name == "" do sender_name = "unknown"
			m.kind = .Game
			utils.short_string_set(&m.text, fmt.tprintf("%s%s: %s", prefix, sender_name, r.text))
		}
		for i in 0 ..< n do social_deliver(sv, recipients[i], &m)
	}
}
