package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"strings"
	"testing"
)

func TestSocialChatChannelsVisibilityAndValidation(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	now := int64(1_800_000_000)
	mk := func(name, faction string) Account {
		t.Helper()
		a, err := st.CreateAccount(ctx, name, "hash", now)
		if err != nil {
			t.Fatal(err)
		}
		if err := st.SaveProfile(ctx, a.ID, faction, "", "", now); err != nil {
			t.Fatalf("profile %s: %v", name, err)
		}
		return a
	}
	alice := mk("Alice", FactionCommunists)
	bob := mk("Bob", FactionCommunists)
	carol := mk("Carol", FactionFascists)
	dave := mk("Dave", FactionNone)
	eve := mk("Eve", FactionCommunists)

	red, err := st.CreateClan(ctx, alice.ID, "Red Star", "RS", now)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := st.JoinClan(ctx, bob.ID, "RS", now); err != nil {
		t.Fatal(err)
	}
	if _, err := st.CreateClan(ctx, carol.ID, "Axis", "AX", now); err != nil {
		t.Fatal(err)
	}
	if _, err := st.CreateClan(ctx, eve.ID, "Lone", "LONE", now); err != nil {
		t.Fatal(err)
	}
	// Alice is friends with Bob and with Carol (cross-faction friendship); Eve is not.
	friend := func(a, b Account, at int64) {
		t.Helper()
		if out, err := st.SendFriendRequest(ctx, a.ID, b.ID, at); err != nil || out != FriendRequestSent {
			t.Fatalf("request %s->%s: %v %v", a.Username, b.Username, out, err)
		}
		if err := st.AcceptFriendRequest(ctx, b.ID, a.ID, at); err != nil {
			t.Fatal(err)
		}
	}
	friend(alice, bob, now)
	friend(alice, carol, now)

	send := func(from Account, channel, text, to string, at int64) SocialMessage {
		t.Helper()
		m, err := st.SendSocialChat(ctx, from.ID, channel, text, to, at)
		if err != nil {
			t.Fatalf("send %s %s: %v", from.Username, channel, err)
		}
		return m
	}
	m1 := send(alice, "faction", "  comms one  ", "", now+1)
	if m1.ID == 0 || m1.Channel != ChatChannelFaction || m1.Faction != FactionCommunists || m1.ClanID != 0 ||
		m1.SenderID != alice.ID || m1.Sender != "Alice" || m1.TargetID != 0 || m1.Target != "" ||
		m1.Text != "comms one" || m1.CreatedAt != now+1 {
		t.Fatalf("faction message: %+v", m1)
	}
	m2 := send(carol, "faction", "fasc one", "", now+2)
	m3 := send(bob, "Faction", "comms two", "", now+3) // channel is normalised to lower case
	if m3.Channel != ChatChannelFaction || m3.Faction != FactionCommunists {
		t.Fatalf("upper-case channel: %+v", m3)
	}
	m4 := send(alice, "clan", "red clan", "", now+4)
	if m4.Channel != ChatChannelClan || m4.Faction != "" || m4.ClanID != red.ID ||
		m4.SenderID != alice.ID || m4.Sender != "Alice" || m4.TargetID != 0 || m4.Target != "" {
		t.Fatalf("clan message: %+v", m4)
	}
	m5 := send(carol, "clan", "axis clan", "", now+5)
	m6 := send(eve, "clan", "lone clan", "", now+6)
	m7 := send(alice, "dm", "hi bob", "bob", now+7) // username lookup is case-insensitive
	if m7.Channel != ChatChannelDM || m7.Faction != "" || m7.ClanID != 0 ||
		m7.SenderID != alice.ID || m7.Sender != "Alice" || m7.TargetID != bob.ID || m7.Target != "Bob" ||
		m7.Text != "hi bob" || m7.CreatedAt != now+7 {
		t.Fatalf("dm message: %+v", m7)
	}
	m8 := send(bob, "dm", "hi alice", "Alice", now+8)
	m9 := send(alice, "dm", "hi carol", "Carol", now+9)
	m10 := send(carol, "dm", "hi alice from carol", "alice", now+10)

	// The stored columns are the contract the gather server polls. Check one row of each
	// channel shape: faction set only for faction, clan_id only for clan, target only for dm.
	checkRow := func(id int64, wantChannel, wantFaction string, wantClan, wantTarget int64, wantSender int64, wantText string, wantAt int64) {
		t.Helper()
		var (
			channel, faction, text string
			clanID, targetID       sql.NullInt64
			senderID               int64
			createdAt              int64
		)
		if err := st.DB().QueryRowContext(ctx, `
			SELECT channel, faction, clan_id, sender_account_id, target_account_id, text, created_at
			FROM social_messages WHERE id = ?`, id).Scan(
			&channel, &faction, &clanID, &senderID, &targetID, &text, &createdAt); err != nil {
			t.Fatal(err)
		}
		if channel != wantChannel || faction != wantFaction || senderID != wantSender || text != wantText || createdAt != wantAt {
			t.Fatalf("stored row %d: channel=%q faction=%q sender=%d text=%q at=%d", id, channel, faction, senderID, text, createdAt)
		}
		if wantClan == 0 {
			if clanID.Valid {
				t.Fatalf("stored row %d: clan_id should be NULL, got %d", id, clanID.Int64)
			}
		} else if !clanID.Valid || clanID.Int64 != wantClan {
			t.Fatalf("stored row %d: clan_id=%+v, want %d", id, clanID, wantClan)
		}
		if wantTarget == 0 {
			if targetID.Valid {
				t.Fatalf("stored row %d: target_account_id should be NULL, got %d", id, targetID.Int64)
			}
		} else if !targetID.Valid || targetID.Int64 != wantTarget {
			t.Fatalf("stored row %d: target_account_id=%+v, want %d", id, targetID, wantTarget)
		}
	}
	checkRow(m1.ID, "faction", FactionCommunists, 0, 0, alice.ID, "comms one", now+1)
	checkRow(m4.ID, "clan", "", red.ID, 0, alice.ID, "red clan", now+4)
	checkRow(m7.ID, "dm", "", 0, bob.ID, alice.ID, "hi bob", now+7)

	ids := func(a Account) []int64 {
		t.Helper()
		msgs, err := st.SocialChatMessages(ctx, a.ID, 0, 100)
		if err != nil {
			t.Fatal(err)
		}
		out := make([]int64, 0, len(msgs))
		for _, m := range msgs {
			out = append(out, m.ID)
		}
		return out
	}
	equalIDs := func(where string, got, want []int64) {
		t.Helper()
		if len(got) != len(want) {
			t.Fatalf("%s sees %v, want %v", where, got, want)
		}
		for i := range want {
			if got[i] != want[i] {
				t.Fatalf("%s sees %v, want %v", where, got, want)
			}
		}
	}
	// Alice: communist faction (1,3), Red Star clan (4), DMs as sender/target (7,8,9,10).
	equalIDs("Alice", ids(alice), []int64{m1.ID, m3.ID, m4.ID, m7.ID, m8.ID, m9.ID, m10.ID})
	// Bob: communist faction (1,3), Red Star clan (4), DMs with Alice (7,8).
	equalIDs("Bob", ids(bob), []int64{m1.ID, m3.ID, m4.ID, m7.ID, m8.ID})
	// Carol: fascist faction (2), Axis clan (5), DMs with Alice (9,10).
	equalIDs("Carol", ids(carol), []int64{m2.ID, m5.ID, m9.ID, m10.ID})
	// Eve: communist faction (1,3), Lone clan (6).
	equalIDs("Eve", ids(eve), []int64{m1.ID, m3.ID, m6.ID})
	// Dave has no faction, no clan and no DMs: nothing is visible, and the list is [].
	daveMsgs, err := st.SocialChatMessages(ctx, dave.ID, 0, 100)
	if err != nil || daveMsgs == nil || len(daveMsgs) != 0 {
		t.Fatalf("Dave visible: %#v %v", daveMsgs, err)
	}

	// Returned messages carry resolved usernames and zero/empty fields for non-DM.
	aliceMsgs, err := st.SocialChatMessages(ctx, alice.ID, 0, 100)
	if err != nil {
		t.Fatal(err)
	}
	for i, m := range aliceMsgs {
		if i > 0 && m.ID <= aliceMsgs[i-1].ID {
			t.Fatalf("messages not ascending: %d then %d", aliceMsgs[i-1].ID, m.ID)
		}
		switch m.ID {
		case m4.ID:
			if m.Channel != "clan" || m.ClanID != red.ID || m.Sender != "Alice" || m.TargetID != 0 || m.Target != "" {
				t.Fatalf("visible clan message: %+v", m)
			}
		case m7.ID:
			if m.Channel != "dm" || m.TargetID != bob.ID || m.Target != "Bob" || m.ClanID != 0 || m.Faction != "" {
				t.Fatalf("visible dm message: %+v", m)
			}
		case m10.ID:
			if m.SenderID != carol.ID || m.Sender != "Carol" || m.TargetID != alice.ID || m.Target != "Alice" {
				t.Fatalf("visible received dm: %+v", m)
			}
		}
	}

	// Leaving a clan hides its old messages from the member; the clan keeps them.
	if err := st.LeaveClan(ctx, bob.ID); err != nil {
		t.Fatal(err)
	}
	equalIDs("Bob after leaving", ids(bob), []int64{m1.ID, m3.ID, m7.ID, m8.ID})
	equalIDs("Alice after Bob left", ids(alice), []int64{m1.ID, m3.ID, m4.ID, m7.ID, m8.ID, m9.ID, m10.ID})
	// Changing faction switches which faction channel a player can see.
	if err := st.SaveProfile(ctx, bob.ID, FactionFascists, "", "", now); err != nil {
		t.Fatal(err)
	}
	equalIDs("Bob after faction change", ids(bob), []int64{m2.ID, m7.ID, m8.ID})
	// Disbanding deletes the clan's messages for everyone (foreign-key cascade).
	if err := st.DisbandClan(ctx, carol.ID); err != nil {
		t.Fatal(err)
	}
	equalIDs("Carol after disband", ids(carol), []int64{m2.ID, m9.ID, m10.ID})
	var dead int
	if err := st.DB().QueryRowContext(ctx, `SELECT COUNT(*) FROM social_messages WHERE id = ?`, m5.ID).Scan(&dead); err != nil || dead != 0 {
		t.Fatalf("clan message after disband: %d %v", dead, err)
	}
	equalIDs("Eve still sees Lone", ids(eve), []int64{m1.ID, m3.ID, m6.ID})

	// Channel prerequisites.
	if _, err := st.SendSocialChat(ctx, dave.ID, "faction", "hi", "", now+20); !errors.Is(err, ErrChatFactionRequired) {
		t.Fatalf("faction chat without faction: %v", err)
	}
	if _, err := st.SendSocialChat(ctx, dave.ID, "clan", "hi", "", now+20); !errors.Is(err, ErrChatClanRequired) {
		t.Fatalf("clan chat without clan: %v", err)
	}
	if _, err := st.SendSocialChat(ctx, dave.ID, "dm", "hi", "Alice", now+20); !errors.Is(err, ErrChatDMNotFriends) {
		t.Fatalf("dm without friendship: %v", err)
	}
	if _, err := st.SendSocialChat(ctx, alice.ID, "dm", "hi", "Eve", now+20); !errors.Is(err, ErrChatDMNotFriends) {
		t.Fatalf("dm to a non-friend: %v", err)
	}
	if _, err := st.SendSocialChat(ctx, alice.ID, "dm", "hi", "alice", now+20); !errors.Is(err, ErrChatDMSelf) {
		t.Fatalf("dm to self: %v", err)
	}
	if _, err := st.SendSocialChat(ctx, alice.ID, "dm", "hi", "Nobody", now+20); !errors.Is(err, ErrPlayerNotFound) {
		t.Fatalf("dm to an unknown player: %v", err)
	}
	if _, err := st.SendSocialChat(ctx, alice.ID, "dm", "hi", "   ", now+20); !errors.Is(err, ErrChatDMNoTarget) {
		t.Fatalf("dm without target: %v", err)
	}
	if _, err := st.SendSocialChat(ctx, alice.ID, "global", "hi", "", now+20); !errors.Is(err, ErrInvalidChatChannel) {
		t.Fatalf("bad channel: %v", err)
	}
	if _, err := st.SendSocialChat(ctx, alice.ID, "", "hi", "", now+20); !errors.Is(err, ErrInvalidChatChannel) {
		t.Fatalf("empty channel: %v", err)
	}

	// Text must be trimmed, non-empty, single-line and at most 200 code points.
	for name, text := range map[string]string{
		"empty":            "",
		"whitespace":       "   \t\n ",
		"newline":          "one\ntwo",
		"tab":              "one\ttwo",
		"control":          "bad\x00text",
		"too long":         strings.Repeat("a", MaxChatTextLength+1),
		"too long unicode": strings.Repeat("é", MaxChatTextLength+1),
	} {
		if _, err := st.SendSocialChat(ctx, alice.ID, "faction", text, "", now+20); !errors.Is(err, ErrInvalidChatText) {
			t.Fatalf("%s text accepted: %v", name, err)
		}
	}
	// 200 two-byte runes fit, and replacement text is valid UTF-8 after trimming.
	exact := strings.Repeat("é", MaxChatTextLength)
	mLong := send(alice, "faction", "  "+exact+"  ", "", now+21)
	if mLong.Text != exact || mLong.Faction != FactionCommunists {
		t.Fatalf("200-rune message: %+v", mLong)
	}
	// None of the rejected sends stored a row: after m10 there is only the long message.
	afterTen, err := st.SocialChatMessages(ctx, alice.ID, m10.ID, 100)
	if err != nil || len(afterTen) != 1 || afterTen[0].ID != mLong.ID {
		t.Fatalf("rows after rejected sends: %+v %v", afterTen, err)
	}
}

func TestSocialChatPaging(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	now := int64(1_800_000_000)
	alice, err := st.CreateAccount(ctx, "Alice", "hash", now)
	if err != nil {
		t.Fatal(err)
	}
	if err := st.SaveProfile(ctx, alice.ID, FactionCommunists, "", "", now); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 105; i++ {
		if _, err := st.SendSocialChat(ctx, alice.ID, "faction", fmt.Sprintf("message %03d", i+1), "", now+int64(i)); err != nil {
			t.Fatalf("send %d: %v", i, err)
		}
	}
	check := func(after int64, limit int, wantLen int, wantFirst, wantLast int64) {
		t.Helper()
		msgs, err := st.SocialChatMessages(ctx, alice.ID, after, limit)
		if err != nil {
			t.Fatal(err)
		}
		if len(msgs) != wantLen {
			t.Fatalf("after=%d limit=%d: got %d messages, want %d", after, limit, len(msgs), wantLen)
		}
		if wantLen == 0 {
			return
		}
		if msgs[0].ID != wantFirst || msgs[len(msgs)-1].ID != wantLast {
			t.Fatalf("after=%d limit=%d: ids %d..%d, want %d..%d", after, limit, msgs[0].ID, msgs[len(msgs)-1].ID, wantFirst, wantLast)
		}
		for i := 1; i < len(msgs); i++ {
			if msgs[i].ID <= msgs[i-1].ID {
				t.Fatalf("after=%d limit=%d: not ascending at %d", after, limit, i)
			}
		}
	}
	// after=0 returns the newest messages, ascending.
	check(0, 0, 50, 56, 105)   // default limit is 50
	check(0, 500, 100, 6, 105) // capped at 100
	check(0, 2, 2, 104, 105)   // newest two
	check(0, -5, 50, 56, 105)  // invalid limit falls back to the default
	check(0, 200, 100, 6, 105) // at the cap
	// after>0 returns messages with id > after, ascending.
	check(50, 10, 10, 51, 60)   // ids above 50
	check(1, 1, 1, 2, 2)        // limit 1
	check(100, 10, 5, 101, 105) // tail
	check(105, 10, 0, 0, 0)     // nothing newer
	check(200, 10, 0, 0, 0)     // far beyond the last id
	// A missing account is ErrNotFound.
	if _, err := st.SocialChatMessages(ctx, 999, 0, 10); !errors.Is(err, ErrNotFound) {
		t.Fatalf("missing account: %v", err)
	}
}

func TestSocialChatSchemaConstraintsAndCascades(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	now := int64(1_800_000_000)
	mk := func(name string) Account {
		t.Helper()
		a, err := st.CreateAccount(ctx, name, "hash", now)
		if err != nil {
			t.Fatal(err)
		}
		return a
	}
	alice := mk("Alice")
	bob := mk("Bob")
	owner := mk("Owner")
	member := mk("Member")
	outsider := mk("Outsider")

	// CHECK constraints: channel and faction.
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO social_messages (channel, text, sender_account_id, created_at) VALUES ('global', 'hi', ?, ?)`, alice.ID, now); err == nil {
		t.Fatal("invalid chat channel accepted")
	}
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO social_messages (channel, faction, text, sender_account_id, created_at) VALUES ('faction', 'monarchists', 'hi', ?, ?)`, alice.ID, now); err == nil {
		t.Fatal("invalid chat faction accepted")
	}
	// Foreign keys: sender, target and clan must exist.
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO social_messages (channel, text, sender_account_id, created_at) VALUES ('faction', 'hi', 999, ?)`, now); err == nil {
		t.Fatal("message from a missing sender accepted")
	}
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO social_messages (channel, text, sender_account_id, target_account_id, created_at) VALUES ('dm', 'hi', ?, 999, ?)`, alice.ID, now); err == nil {
		t.Fatal("message to a missing target accepted")
	}
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO social_messages (channel, clan_id, text, sender_account_id, created_at) VALUES ('clan', 999, 'hi', ?, ?)`, alice.ID, now); err == nil {
		t.Fatal("clan message for a missing clan accepted")
	}

	// Disbanding a clan cascades its messages away.
	if err := st.SaveProfile(ctx, owner.ID, FactionCommunists, "", "", now); err != nil {
		t.Fatal(err)
	}
	if err := st.SaveProfile(ctx, member.ID, FactionCommunists, "", "", now); err != nil {
		t.Fatal(err)
	}
	if err := st.SaveProfile(ctx, outsider.ID, FactionCommunists, "", "", now); err != nil {
		t.Fatal(err)
	}
	if _, err := st.CreateClan(ctx, owner.ID, "Temp Clan", "TMP", now); err != nil {
		t.Fatal(err)
	}
	if _, err := st.JoinClan(ctx, member.ID, "TMP", now); err != nil {
		t.Fatal(err)
	}
	if _, err := st.SendSocialChat(ctx, member.ID, "clan", "clan hello", "", now+1); err != nil {
		t.Fatal(err)
	}
	if _, err := st.SendSocialChat(ctx, outsider.ID, "faction", "bye", "", now+2); err != nil {
		t.Fatal(err)
	}
	var count int
	if err := st.DB().QueryRowContext(ctx, `SELECT COUNT(*) FROM social_messages`).Scan(&count); err != nil || count != 2 {
		t.Fatalf("message rows: %d %v", count, err)
	}
	if err := st.DisbandClan(ctx, owner.ID); err != nil {
		t.Fatal(err)
	}
	if err := st.DB().QueryRowContext(ctx, `SELECT COUNT(*) FROM social_messages WHERE channel = 'clan'`).Scan(&count); err != nil || count != 0 {
		t.Fatalf("clan messages after disband: %d %v", count, err)
	}
	// Deleting a sender account removes their messages.
	if _, err := st.DB().ExecContext(ctx, `DELETE FROM accounts WHERE id = ?`, outsider.ID); err != nil {
		t.Fatal(err)
	}
	if err := st.DB().QueryRowContext(ctx, `SELECT COUNT(*) FROM social_messages`).Scan(&count); err != nil || count != 0 {
		t.Fatalf("messages after sender delete: %d %v", count, err)
	}

	// Deleting a DM target removes the message too.
	if out, err := st.SendFriendRequest(ctx, alice.ID, bob.ID, now+3); err != nil || out != FriendRequestSent {
		t.Fatalf("friend request: %v %v", out, err)
	}
	if err := st.AcceptFriendRequest(ctx, bob.ID, alice.ID, now+4); err != nil {
		t.Fatal(err)
	}
	if _, err := st.SendSocialChat(ctx, alice.ID, "dm", "hi bob", "Bob", now+5); err != nil {
		t.Fatal(err)
	}
	if _, err := st.DB().ExecContext(ctx, `DELETE FROM accounts WHERE id = ?`, bob.ID); err != nil {
		t.Fatal(err)
	}
	if err := st.DB().QueryRowContext(ctx, `SELECT COUNT(*) FROM social_messages`).Scan(&count); err != nil || count != 0 {
		t.Fatalf("messages after target delete: %d %v", count, err)
	}
}
