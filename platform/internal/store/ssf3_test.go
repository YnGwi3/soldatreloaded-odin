package store

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
)

func TestSSF3LeaderboardProfileAndMatchContract(t *testing.T) {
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
	carol := mk("carol")
	dave := mk("dave")
	eve := mk("Eve")
	frank := mk("Frank")
	zero := mk("Zero")
	grace := mk("Grace")

	// Before anyone plays: the board is empty, and an account with no rating row reads as
	// 1000 MMR with zero games and win rate, in both the store and the profile JSON.
	empty, err := st.SSF3Leaderboard(ctx, 50)
	if err != nil || empty == nil || len(empty) != 0 {
		t.Fatalf("empty SSF3 leaderboard: %#v %v", empty, err)
	}
	if got, err := st.SSF3For(ctx, alice.ID); err != nil || got != (SSF3Rating{MMR: 1000}) {
		t.Fatalf("default rating: %+v %v", got, err)
	}
	profile, err := st.ProfileByID(ctx, alice.ID)
	if err != nil || profile.SSF3 != (SSF3Rating{MMR: 1000}) {
		t.Fatalf("default profile ssf3: %+v %v", profile.SSF3, err)
	}
	raw, err := json.Marshal(profile)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(raw), `"ssf3":{"mmr":1000,"games":0,"wins":0,"losses":0,"win_rate":0}`) {
		t.Fatalf("default ssf3 JSON: %s", raw)
	}

	exec := func(sql string, args ...any) {
		t.Helper()
		if _, err := st.DB().ExecContext(ctx, sql, args...); err != nil {
			t.Fatalf("%s: %v", sql, err)
		}
	}
	// Gather MMR is different from SSF3 MMR, and Bob has an honour, so the entries show
	// the normal gather Account joined to the SSF3 rating.
	exec(`UPDATE accounts SET mmr = 1250 WHERE id = ?`, bob.ID)
	exec(`UPDATE accounts SET mmr = 900 WHERE id = ?`, alice.ID)
	exec(`INSERT INTO matches (id, started_at, ended_at, status) VALUES (1, ?, ?, 'completed')`, now, now+1800)
	exec(`INSERT INTO gather_honours (match_id, voter_account_id, target_account_id, kind, created_at) VALUES (1, ?, ?, 'honour', ?)`,
		alice.ID, bob.ID, now+1801)

	// Ratings as the gather server leaves them after completed matches, written with the
	// same upsert the server uses. Grace has no row and Zero has a row with games = 0;
	// neither may appear on the board.
	upsert := `INSERT INTO ssf3_ratings (account_id, mmr, games, wins, losses, updated_at) VALUES (?, ?, ?, ?, ?, ?)
		ON CONFLICT(account_id) DO UPDATE SET
			mmr = excluded.mmr, games = excluded.games,
			wins = excluded.wins, losses = excluded.losses, updated_at = excluded.updated_at`
	for _, r := range []struct {
		a            Account
		mmr, games   int
		wins, losses int
	}{
		{alice, 1080, 3, 2, 1},
		{bob, 1080, 5, 4, 1},
		{carol, 1050, 2, 1, 1},
		{dave, 1000, 2, 1, 1},
		{eve, 1100, 1, 1, 0},
		{frank, 1000, 2, 1, 1},
		{zero, 1000, 0, 0, 0},
	} {
		exec(upsert, r.a.ID, r.mmr, r.games, r.wins, r.losses, now+10)
	}
	// A completed match row exactly as the server writes it in the same transaction.
	exec(`INSERT INTO ssf3_matches (winner_account_id, loser_account_id, winner_fighter, loser_fighter,
			winner_mmr_before, winner_mmr_after, loser_mmr_before, loser_mmr_after, winner_rounds, loser_rounds, ended_at)
		VALUES (?, ?, 'Ryu', 'Ken', 1084, 1100, 1066, 1050, 2, 1, ?)`, eve.ID, carol.ID, now+500)
	var (
		winnerFighter, loserFighter                        string
		wBefore, wAfter, lBefore, lAfter, wRounds, lRounds int
		endedAt                                            int64
	)
	if err := st.DB().QueryRowContext(ctx, `
		SELECT winner_fighter, loser_fighter, winner_mmr_before, winner_mmr_after,
		       loser_mmr_before, loser_mmr_after, winner_rounds, loser_rounds, ended_at
		FROM ssf3_matches WHERE winner_account_id = ? AND loser_account_id = ?`, eve.ID, carol.ID).Scan(
		&winnerFighter, &loserFighter, &wBefore, &wAfter, &lBefore, &lAfter, &wRounds, &lRounds, &endedAt); err != nil {
		t.Fatal(err)
	}
	if winnerFighter != "Ryu" || loserFighter != "Ken" || wBefore != 1084 || wAfter != 1100 ||
		lBefore != 1066 || lAfter != 1050 || wRounds != 2 || lRounds != 1 || endedAt != now+500 {
		t.Fatalf("ssf3 match row: %q/%q %d->%d %d->%d rounds %d/%d at %d",
			winnerFighter, loserFighter, wBefore, wAfter, lBefore, lAfter, wRounds, lRounds, endedAt)
	}

	// Order: SSF3 MMR desc, wins desc, username NOCASE. dave and Frank tie on 1000 MMR and
	// one win, so dave comes before Frank (a binary sort would put "Frank" first). Zero
	// (games 0) and Grace (no row) are left out.
	entries, err := st.SSF3Leaderboard(ctx, 50)
	if err != nil {
		t.Fatal(err)
	}
	wantOrder := []string{"Eve", "Bob", "Alice", "carol", "dave", "Frank"}
	if len(entries) != len(wantOrder) {
		t.Fatalf("leaderboard entries: %d %+v", len(entries), entries)
	}
	for i, want := range wantOrder {
		if entries[i].Account.Username != want {
			t.Fatalf("entry %d: got %q want %q (%+v)", i, entries[i].Account.Username, want, entries)
		}
	}
	// Eve: 1/1 (100%). Bob: 4/5, SSF3 MMR 1080 while gather MMR is 1250, honour joined in.
	if entries[0].Account.Username != "Eve" || entries[0].MMR != 1100 || entries[0].Games != 1 ||
		entries[0].Wins != 1 || entries[0].Losses != 0 || entries[0].WinRate != 1 {
		t.Fatalf("Eve entry: %+v", entries[0])
	}
	bobEntry := entries[1]
	if bobEntry.MMR != 1080 || bobEntry.Games != 5 || bobEntry.Wins != 4 || bobEntry.Losses != 1 || bobEntry.WinRate != 4.0/5.0 {
		t.Fatalf("Bob entry: %+v", bobEntry)
	}
	if bobEntry.Account.ID != bob.ID || bobEntry.Account.MMR != 1250 ||
		bobEntry.Account.Honour != 1 || bobEntry.Account.HonourScore != 1 {
		t.Fatalf("Bob account fields: %+v", bobEntry.Account)
	}
	aliceEntry := entries[2]
	if aliceEntry.MMR != 1080 || aliceEntry.Games != 3 || aliceEntry.Wins != 2 || aliceEntry.Losses != 1 ||
		aliceEntry.WinRate != 2.0/3.0 || aliceEntry.Account.MMR != 900 {
		t.Fatalf("Alice entry: %+v", aliceEntry)
	}
	if entries[3].Account.Username != "carol" || entries[3].MMR != 1050 || entries[3].Games != 2 ||
		entries[3].Wins != 1 || entries[3].Losses != 1 || entries[3].WinRate != 1.0/2.0 {
		t.Fatalf("carol entry: %+v", entries[3])
	}
	for _, i := range []int{4, 5} {
		if entries[i].MMR != 1000 || entries[i].Games != 2 || entries[i].Wins != 1 ||
			entries[i].Losses != 1 || entries[i].WinRate != 1.0/2.0 {
			t.Fatalf("tied entry %d: %+v", i, entries[i])
		}
	}
	// Limit and default limit.
	top, err := st.SSF3Leaderboard(ctx, 2)
	if err != nil || len(top) != 2 || top[0].Account.Username != "Eve" || top[1].Account.Username != "Bob" {
		t.Fatalf("limited leaderboard: %+v %v", top, err)
	}
	all, err := st.SSF3Leaderboard(ctx, 0)
	if err != nil || len(all) != 6 {
		t.Fatalf("default-limit leaderboard: %d %v", len(all), err)
	}

	// SSF3For: a rated row, a games=0 row, and no row at all.
	for _, tc := range []struct {
		a    Account
		want SSF3Rating
	}{
		{alice, SSF3Rating{MMR: 1080, Games: 3, Wins: 2, Losses: 1, WinRate: 2.0 / 3.0}},
		{eve, SSF3Rating{MMR: 1100, Games: 1, Wins: 1, Losses: 0, WinRate: 1}},
		{zero, SSF3Rating{MMR: 1000}},
		{grace, SSF3Rating{MMR: 1000}},
	} {
		got, err := st.SSF3For(ctx, tc.a.ID)
		if err != nil || got != tc.want {
			t.Fatalf("SSF3For(%s): got %+v want %+v (%v)", tc.a.Username, got, tc.want, err)
		}
	}

	// Profile carries the ssf3 block alongside the existing fields, for both a rated and an
	// unrated player.
	profile, err = st.ProfileByID(ctx, alice.ID)
	if err != nil || profile.SSF3 != (SSF3Rating{MMR: 1080, Games: 3, Wins: 2, Losses: 1, WinRate: 2.0 / 3.0}) {
		t.Fatalf("Alice profile ssf3: %+v %v", profile.SSF3, err)
	}
	raw, err = json.Marshal(profile)
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{
		`"ssf3":{"mmr":1080,"games":3,"wins":2,"losses":1,"win_rate":`,
		`"deathmatch":{`, `"faction":`, `"clan":`, `"recent":`,
	} {
		if !strings.Contains(string(raw), want) {
			t.Fatalf("Alice profile JSON missing %q: %s", want, raw)
		}
	}
	byName, err := st.ProfileByUsername(ctx, "grace")
	if err != nil || byName.SSF3 != (SSF3Rating{MMR: 1000}) {
		t.Fatalf("Grace profile ssf3: %+v %v", byName.SSF3, err)
	}

	// Upsert contract: the server's ON CONFLICT update changes the row and the board
	// reorders (Alice 1090 passes Bob 1080).
	exec(upsert, alice.ID, 1090, 4, 3, 1, now+50)
	got, err := st.SSF3For(ctx, alice.ID)
	if err != nil || got != (SSF3Rating{MMR: 1090, Games: 4, Wins: 3, Losses: 1, WinRate: 3.0 / 4.0}) {
		t.Fatalf("upserted Alice: %+v %v", got, err)
	}
	entries, err = st.SSF3Leaderboard(ctx, 50)
	if err != nil || len(entries) != 6 || entries[0].Account.Username != "Eve" ||
		entries[1].Account.Username != "Alice" || entries[2].Account.Username != "Bob" {
		t.Fatalf("order after upsert: %+v %v", entries, err)
	}
}

func TestSSF3SchemaConstraintsAndCascade(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	now := int64(1_800_000_000)
	alice, err := st.CreateAccount(ctx, "Alice", "hash", now)
	if err != nil {
		t.Fatal(err)
	}
	bob, err := st.CreateAccount(ctx, "Bob", "hash", now)
	if err != nil {
		t.Fatal(err)
	}
	// Unknown accounts are rejected by the foreign keys.
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO ssf3_ratings (account_id, mmr) VALUES (999, 1000)`); err == nil {
		t.Fatal("rating for a missing account accepted")
	}
	if _, err := st.DB().ExecContext(ctx, `
		INSERT INTO ssf3_matches (winner_account_id, loser_account_id, winner_fighter, loser_fighter,
			winner_mmr_before, winner_mmr_after, loser_mmr_before, loser_mmr_after, ended_at)
		VALUES (?, 999, 'Ryu', 'Ken', 1000, 1016, 1000, 984, ?)`, alice.ID, now); err == nil {
		t.Fatal("match with a missing loser accepted")
	}
	// A bare rating row takes the documented defaults: 1000 MMR, zero games and win rate.
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO ssf3_ratings (account_id) VALUES (?)`, alice.ID); err != nil {
		t.Fatal(err)
	}
	if got, err := st.SSF3For(ctx, alice.ID); err != nil || got != (SSF3Rating{MMR: 1000}) {
		t.Fatalf("default row: %+v %v", got, err)
	}
	// A row with no games played is not on the leaderboard.
	if entries, err := st.SSF3Leaderboard(ctx, 50); err != nil || entries == nil || len(entries) != 0 {
		t.Fatalf("games=0 row on the board: %#v %v", entries, err)
	}
	// Deleting an account cascades its rating row.
	if _, err := st.DB().ExecContext(ctx, `DELETE FROM accounts WHERE id = ?`, alice.ID); err != nil {
		t.Fatal(err)
	}
	var count int
	if err := st.DB().QueryRowContext(ctx, `SELECT COUNT(*) FROM ssf3_ratings WHERE account_id = ?`, alice.ID).Scan(&count); err != nil || count != 0 {
		t.Fatalf("rating after account delete: %d %v", count, err)
	}
	// Once Bob has played, he appears.
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO ssf3_ratings (account_id, mmr, games, wins, losses, updated_at) VALUES (?, 1016, 1, 1, 0, ?)`, bob.ID, now); err != nil {
		t.Fatal(err)
	}
	entries, err := st.SSF3Leaderboard(ctx, 50)
	if err != nil || len(entries) != 1 || entries[0].Account.ID != bob.ID || entries[0].MMR != 1016 || entries[0].WinRate != 1 {
		t.Fatalf("board with one rated player: %+v %v", entries, err)
	}
}
