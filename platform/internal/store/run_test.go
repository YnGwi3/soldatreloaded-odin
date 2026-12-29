package store

import (
	"context"
	"testing"
)

func seedRunStore(t *testing.T) (*Store, map[string]Account) {
	t.Helper()
	st := openTest(t)
	ctx := context.Background()
	now := int64(1_800_000_000)
	accounts := make(map[string]Account)
	for _, name := range []string{"Alice", "Bob", "Cara", "Dan"} {
		account, err := st.CreateAccount(ctx, name, "hash", now)
		if err != nil {
			t.Fatal(err)
		}
		accounts[name] = account
	}
	exec := func(sql string, args ...any) {
		t.Helper()
		if _, err := st.DB().ExecContext(ctx, sql, args...); err != nil {
			t.Fatalf("%s: %v", sql, err)
		}
	}
	for _, mapName := range []string{"ctf_Guardian", "ctf_Mint"} {
		exec(`INSERT INTO run_routes(mode, map_name, revision, active, registered_at) VALUES ('run', ?, 1, 1, ?)`, mapName, now)
	}
	// An old revision's entries must never leak into the active board.
	exec(`INSERT INTO run_routes(mode, map_name, revision, active, registered_at) VALUES ('run', 'ctf_Guardian', 0, 0, ?)`, now)
	exec(`INSERT INTO run_bests(mode, map_name, revision, account_id, ticks, achieved_at)
		VALUES ('run', 'ctf_Guardian', 0, ?, 1, 1)`, accounts["Dan"].ID)
	times := []struct {
		mapName string
		name    string
		ticks   int
		at      int64
	}{
		{"ctf_Guardian", "Alice", 1000, 100},
		{"ctf_Guardian", "Bob", 1100, 200},
		{"ctf_Guardian", "Cara", 1200, 300},
		{"ctf_Guardian", "Dan", 1300, 400},
		{"ctf_Mint", "Alice", 900, 100},
		{"ctf_Mint", "Dan", 950, 200},
		{"ctf_Mint", "Bob", 970, 300},
		{"ctf_Mint", "Cara", 1000, 400},
	}
	for _, entry := range times {
		exec(`INSERT INTO run_bests(mode, map_name, revision, account_id, ticks, achieved_at)
			VALUES ('run', ?, 1, ?, ?, ?)`, entry.mapName, accounts[entry.name].ID, entry.ticks, entry.at)
	}
	return st, accounts
}

func TestRunRankingPodiumsPointsAndActiveRevision(t *testing.T) {
	st, accounts := seedRunStore(t)
	ctx := context.Background()
	// Only the three active route revisions count; the inactive old one is ignored.
	exec := func(sql string, args ...any) {
		t.Helper()
		if _, err := st.DB().ExecContext(ctx, sql, args...); err != nil {
			t.Fatalf("%s: %v", sql, err)
		}
	}
	exec(`INSERT INTO run_routes(mode, map_name, revision, active, registered_at) VALUES ('run', 'ctf_Blade', 1, 1, 1800000000)`)

	maps, err := st.RunMaps(ctx, RunMode)
	if err != nil {
		t.Fatal(err)
	}
	if len(maps) != 3 || maps[0].Map != "ctf_Blade" || maps[1].Map != "ctf_Guardian" {
		t.Fatalf("active maps: %+v", maps)
	}

	board, err := st.RunMapBoard(ctx, RunMode, "ctf_Guardian", 10)
	if err != nil {
		t.Fatal(err)
	}
	if board.Revision != 1 || len(board.Entries) != 4 {
		t.Fatalf("Guardian board: %+v", board)
	}
	wantNames := []string{"Alice", "Bob", "Cara", "Dan"}
	wantMedals := []string{"gold", "silver", "bronze", ""}
	for i, entry := range board.Entries {
		if entry.Position != i+1 || entry.Account.Username != wantNames[i] || entry.Medal != wantMedals[i] {
			t.Fatalf("Guardian entry %d: %+v", i, entry)
		}
		if entry.Ticks != 1000+i*100 {
			t.Fatalf("Guardian times: %+v", board.Entries)
		}
	}

	global, err := st.RunLeaderboard(ctx, RunMode, 10)
	if err != nil {
		t.Fatal(err)
	}
	want := []struct {
		name                         string
		points, gold, silver, bronze int
	}{
		{"Alice", 6, 2, 0, 0},
		{"Bob", 3, 0, 1, 1},
		{"Dan", 2, 0, 1, 0},
		{"Cara", 1, 0, 0, 1},
	}
	if len(global) != len(want) {
		t.Fatalf("global board: %+v", global)
	}
	for i, entry := range global {
		w := want[i]
		if entry.Account.Username != w.name || entry.Points != w.points || entry.Gold != w.gold ||
			entry.Silver != w.silver || entry.Bronze != w.bronze {
			t.Fatalf("global entry %d: got %+v, want %+v", i, entry, w)
		}
	}

	profile, err := st.RunProfile(ctx, accounts["Alice"].ID, RunMode)
	if err != nil {
		t.Fatal(err)
	}
	if len(profile) != 2 || profile[0].Map != "ctf_Guardian" || profile[0].Position != 1 ||
		profile[0].Medal != "gold" || profile[0].Points != 3 {
		t.Fatalf("Alice's run profile: %+v", profile)
	}

	// Equal times are placed by who achieved them first.
	exec(`UPDATE run_bests SET ticks = 1000, achieved_at = 50 WHERE map_name = 'ctf_Guardian' AND account_id = ?`, accounts["Bob"].ID)
	board, err = st.RunMapBoard(ctx, RunMode, "ctf_Guardian", 10)
	if err != nil {
		t.Fatal(err)
	}
	if board.Entries[0].Account.Username != "Bob" || board.Entries[0].Ticks != 1000 ||
		board.Entries[1].Account.Username != "Alice" || board.Entries[1].Ticks != 1000 {
		t.Fatalf("tie order: %+v", board.Entries)
	}

	// A new route revision hides every old time until accounts run the new course.
	exec(`UPDATE run_routes SET active = 0 WHERE mode = 'run' AND map_name = 'ctf_Guardian' AND revision = 1`)
	exec(`INSERT INTO run_routes(mode, map_name, revision, active, registered_at) VALUES ('run', 'ctf_Guardian', 2, 1, 1800000100)`)
	board, err = st.RunMapBoard(ctx, RunMode, "ctf_Guardian", 10)
	if err != nil {
		t.Fatal(err)
	}
	if board.Revision != 2 || len(board.Entries) != 0 {
		t.Fatalf("new route revision should have an empty board: %+v", board)
	}
}
