package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"path/filepath"
	"strings"
	"testing"
)

func TestSSMLeaderboardProfileAndMatchContract(t *testing.T) {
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

	// Before anyone plays: the board is empty, and an account with no row reads as the
	// default 1000 MMR with a zero career in both the store and the profile JSON.
	empty, err := st.SSMLeaderboard(ctx, 50)
	if err != nil || empty == nil || len(empty) != 0 {
		t.Fatalf("empty SSM leaderboard: %#v %v", empty, err)
	}
	if got, err := st.SSMFor(ctx, alice.ID); err != nil || got != (SSMRating{MMR: 1000}) {
		t.Fatalf("default rating: %+v %v", got, err)
	}
	profile, err := st.ProfileByID(ctx, alice.ID)
	if err != nil || profile.SSM != (SSMRating{MMR: 1000}) {
		t.Fatalf("default profile ssm: %+v %v", profile.SSM, err)
	}
	raw, err := json.Marshal(profile)
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{
		`"ssm":{"rounds":0,"kills":0,"deaths":0,"wins":0`,
		`"kd_ratio":0,"win_rate":0`, `"damage_ratio":0`, `"accuracy":0`, `"headshot_ratio":0,"mmr":1000}`,
	} {
		if !strings.Contains(string(raw), want) {
			t.Fatalf("default ssm JSON missing %q: %s", want, raw)
		}
	}

	exec := func(sql string, args ...any) {
		t.Helper()
		if _, err := st.DB().ExecContext(ctx, sql, args...); err != nil {
			t.Fatalf("%s: %v", sql, err)
		}
	}
	exec(`UPDATE accounts SET mmr = 1250 WHERE id = ?`, bob.ID)
	exec(`UPDATE accounts SET mmr = 900 WHERE id = ?`, alice.ID)
	exec(`INSERT INTO matches (id, started_at, ended_at, status) VALUES (1, ?, ?, 'completed')`, now, now+1800)
	exec(`INSERT INTO gather_honours (match_id, voter_account_id, target_account_id, kind, created_at) VALUES (1, ?, ?, 'honour', ?)`,
		alice.ID, bob.ID, now+1801)

	// The gather server upserts these rows: the free-for-all TrueSkill rating plus the
	// deathmatch-style career counters. Zero has a games = 0 row and Grace has none;
	// neither appears on the board.
	upsert := `INSERT OR REPLACE INTO ssm_ratings (
		account_id, mmr, mu, sigma, games, wins, losses,
		kills, deaths, damage_dealt, damage_taken, headshots, shots_fired, shots_hit, updated_at)
		VALUES (?, ?, 25.0, 8.333333333333334, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`
	type row struct {
		a                       Account
		mmr, games, wins, kills int
		deaths                  int
	}
	rows := []row{
		{alice, 1080, 3, 2, 18, 6},
		{bob, 1080, 5, 4, 21, 9},
		{carol, 1050, 2, 1, 8, 4},
		{dave, 1000, 2, 1, 7, 2},
		{eve, 1100, 1, 1, 5, 1},
		{frank, 1000, 2, 1, 7, 2},
		{zero, 1000, 0, 0, 0, 0},
	}
	for _, r := range rows {
		exec(upsert, r.a.ID, r.mmr, r.games, r.wins, r.games-r.wins,
			r.kills, r.deaths, 1000, 500, 2, 40, 15, now+10)
	}

	// Order: MMR desc, wins desc, kills desc, fewer deaths, username NOCASE. dave and
	// Frank tie on every counter except the name, so dave comes first. Zero and Grace are
	// left out.
	entries, err := st.SSMLeaderboard(ctx, 50)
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
	if entries[0].MMR != 1100 || entries[0].Rounds != 1 || entries[0].Wins != 1 ||
		entries[0].Kills != 5 || entries[0].Deaths != 1 || entries[0].WinRate != 1 ||
		entries[0].KDRatio != 5 {
		t.Fatalf("Eve entry: %+v", entries[0])
	}
	bobEntry := entries[1]
	if bobEntry.MMR != 1080 || bobEntry.Rounds != 5 || bobEntry.Wins != 4 ||
		bobEntry.Kills != 21 || bobEntry.Deaths != 9 || bobEntry.WinRate != 4.0/5.0 ||
		bobEntry.KDRatio != 21.0/9.0 {
		t.Fatalf("Bob entry: %+v", bobEntry)
	}
	if bobEntry.Account.ID != bob.ID || bobEntry.Account.MMR != 1250 ||
		bobEntry.Account.Honour != 1 || bobEntry.Account.HonourScore != 1 {
		t.Fatalf("Bob account fields: %+v", bobEntry.Account)
	}
	aliceEntry := entries[2]
	if aliceEntry.MMR != 1080 || aliceEntry.Rounds != 3 || aliceEntry.Wins != 2 ||
		aliceEntry.Kills != 18 || aliceEntry.Deaths != 6 || aliceEntry.WinRate != 2.0/3.0 ||
		aliceEntry.Account.MMR != 900 {
		t.Fatalf("Alice entry: %+v", aliceEntry)
	}
	// Limit and default limit.
	top, err := st.SSMLeaderboard(ctx, 2)
	if err != nil || len(top) != 2 || top[0].Account.Username != "Eve" || top[1].Account.Username != "Bob" {
		t.Fatalf("limited leaderboard: %+v %v", top, err)
	}
	all, err := st.SSMLeaderboard(ctx, 0)
	if err != nil || len(all) != 6 {
		t.Fatalf("default-limit leaderboard: %d %v", len(all), err)
	}

	// SSMFor: a played row, a games=0 row, and no row.
	for _, tc := range []struct {
		a    Account
		want SSMRating
	}{
		{alice, SSMRating{
			MMR: 1080, Rounds: 3, Kills: 18, Deaths: 6, Wins: 2,
			KDRatio: 3, WinRate: 2.0 / 3.0, DamageDealt: 1000, DamageTaken: 500,
			Headshots: 2, ShotsFired: 40, ShotsHit: 15, DamageRatio: 2,
			Accuracy: 15.0 / 40.0, HeadshotRatio: 2.0 / 15.0,
		}},
		{zero, SSMRating{MMR: 1000}},
		{grace, SSMRating{MMR: 1000}},
	} {
		got, err := st.SSMFor(ctx, tc.a.ID)
		if err != nil || got != tc.want {
			t.Fatalf("SSMFor(%s): got %+v want %+v (%v)", tc.a.Username, got, tc.want, err)
		}
	}

	// Profile carries the ssm block alongside the existing fields.
	profile, err = st.ProfileByID(ctx, alice.ID)
	if err != nil || profile.SSM != (SSMRating{
		MMR: 1080, Rounds: 3, Kills: 18, Deaths: 6, Wins: 2,
		KDRatio: 3, WinRate: 2.0 / 3.0, DamageDealt: 1000, DamageTaken: 500,
		Headshots: 2, ShotsFired: 40, ShotsHit: 15, DamageRatio: 2,
		Accuracy: 15.0 / 40.0, HeadshotRatio: 2.0 / 15.0,
	}) {
		t.Fatalf("Alice profile ssm: %+v %v", profile.SSM, err)
	}
	raw, err = json.Marshal(profile)
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{
		`"ssm":{"rounds":3,"kills":18,"deaths":6,"wins":2`,
		`"kd_ratio":3,"win_rate":0.6666666666666666`,
		`"deathmatch":{`, `"faction":`, `"clan":`, `"recent":`,
	} {
		if !strings.Contains(string(raw), want) {
			t.Fatalf("Alice profile JSON missing %q: %s", want, raw)
		}
	}
	byName, err := st.ProfileByUsername(ctx, "grace")
	if err != nil || byName.SSM != (SSMRating{MMR: 1000}) {
		t.Fatalf("Grace profile ssm: %+v %v", byName.SSM, err)
	}

	// Upsert contract: the board reorders when Alice's rating rises past Bob's.
	exec(upsert, alice.ID, 1090, 4, 3, 1, 24, 8, 1200, 600, 3, 50, 20, now+50)
	got, err := st.SSMFor(ctx, alice.ID)
	if err != nil || got.MMR != 1090 || got.Rounds != 4 || got.Wins != 3 || got.Kills != 24 || got.Deaths != 8 {
		t.Fatalf("upserted Alice: %+v %v", got, err)
	}
	entries, err = st.SSMLeaderboard(ctx, 50)
	if err != nil || len(entries) != 6 || entries[0].Account.Username != "Eve" ||
		entries[1].Account.Username != "Alice" || entries[2].Account.Username != "Bob" {
		t.Fatalf("order after upsert: %+v %v", entries, err)
	}
}

func TestSSMSchemaConstraintsAndCascade(t *testing.T) {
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
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO ssm_ratings (account_id, mmr) VALUES (999, 1000)`); err == nil {
		t.Fatal("rating for a missing account accepted")
	}
	// A bare rating row takes the documented defaults: 1000 MMR, zero career.
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO ssm_ratings (account_id) VALUES (?)`, alice.ID); err != nil {
		t.Fatal(err)
	}
	if got, err := st.SSMFor(ctx, alice.ID); err != nil || got != (SSMRating{MMR: 1000}) {
		t.Fatalf("default row: %+v %v", got, err)
	}
	// A row with no games played is not on the leaderboard.
	if entries, err := st.SSMLeaderboard(ctx, 50); err != nil || entries == nil || len(entries) != 0 {
		t.Fatalf("games=0 row on the board: %#v %v", entries, err)
	}
	// Deleting an account cascades its rating row.
	if _, err := st.DB().ExecContext(ctx, `DELETE FROM accounts WHERE id = ?`, alice.ID); err != nil {
		t.Fatal(err)
	}
	var count int
	if err := st.DB().QueryRowContext(ctx, `SELECT COUNT(*) FROM ssm_ratings WHERE account_id = ?`, alice.ID).Scan(&count); err != nil || count != 0 {
		t.Fatalf("rating after account delete: %d %v", count, err)
	}
	// Once Bob has played, he appears with the deathmatch-style counters.
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO ssm_ratings (account_id, mmr, games, wins, kills, deaths, updated_at) VALUES (?, 1016, 1, 1, 5, 1, ?)`, bob.ID, now); err != nil {
		t.Fatal(err)
	}
	entries, err := st.SSMLeaderboard(ctx, 50)
	if err != nil || len(entries) != 1 || entries[0].Account.ID != bob.ID || entries[0].MMR != 1016 ||
		entries[0].WinRate != 1 || entries[0].Kills != 5 || entries[0].Deaths != 1 {
		t.Fatalf("board with one rated player: %+v %v", entries, err)
	}
}

func TestSSMLegacyTablesMigrated(t *testing.T) {
	path := filepath.Join(t.TempDir(), "gather.db")
	st, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	alice, err := st.CreateAccount(ctx, "Alice", "hash", 1_800_000_000)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO ssm_ratings (account_id, mmr, games, wins, kills, deaths) VALUES (?, 1234, 3, 2, 9, 4)`, alice.ID); err != nil {
		t.Fatal(err)
	}
	if err := st.Close(); err != nil {
		t.Fatal(err)
	}

	db, err := sql.Open("sqlite", "file:"+path)
	if err != nil {
		t.Fatal(err)
	}
	for _, stmt := range []string{
		`ALTER TABLE ssm_ratings RENAME TO ssf3_ratings`,
		`ALTER TABLE ssm_matches RENAME TO ssf3_matches`,
	} {
		if _, err := db.Exec(stmt); err != nil {
			t.Fatalf("%s: %v", stmt, err)
		}
	}
	if err := db.Close(); err != nil {
		t.Fatal(err)
	}

	st, err = Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	got, err := st.SSMFor(ctx, alice.ID)
	if err != nil || got.MMR != 1234 || got.Rounds != 3 || got.Wins != 2 || got.Kills != 9 || got.Deaths != 4 {
		t.Fatalf("migrated SSM rating: %+v %v", got, err)
	}
	for _, table := range []string{"ssm_ratings", "ssm_matches"} {
		if ok, err := tableExists(st.DB(), table); err != nil || !ok {
			t.Fatalf("migrated table %s missing: %v", table, err)
		}
	}
	for _, table := range []string{"ssf3_ratings", "ssf3_matches"} {
		if ok, err := tableExists(st.DB(), table); err != nil || ok {
			t.Fatalf("legacy table %s still present: %v", table, err)
		}
	}
}
