package web

import (
	"encoding/json"
	"net/http"
	"strings"
	"testing"

	"soldatreloaded/platform/internal/store"
)

func seedRunWeb(t *testing.T, st *store.Store, accounts ...authResponse) {
	t.Helper()
	exec := func(sql string, args ...any) {
		t.Helper()
		if _, err := st.DB().Exec(sql, args...); err != nil {
			t.Fatalf("seed run: %v", err)
		}
	}
	now := int64(1_800_000_000)
	exec(`INSERT INTO run_routes(mode, map_name, revision, active, registered_at)
		VALUES ('run', 'ctf_Guardian', 1, 1, ?), ('rope', 'ctf_Guardian', 1, 1, ?)`, now, now)
	times := []struct {
		name  string
		ticks int
		at    int64
	}{
		{"Alice", 1000, 100},
		{"Bob", 1100, 200},
		{"Cara", 1200, 300},
	}
	for _, entry := range times {
		var id int64
		for _, account := range accounts {
			if account.Account.Username == entry.name {
				id = account.Account.ID
			}
		}
		exec(`INSERT INTO run_bests(mode, map_name, revision, account_id, ticks, achieved_at)
			VALUES ('run', 'ctf_Guardian', 1, ?, ?, ?)`, id, entry.ticks, entry.at)
	}
}

func TestRunLeaderboardPageAndAPI(t *testing.T) {
	ts, _, st := newTestServer(t)
	alice := registerAccount(t, ts, "Alice", "correct horse battery")
	bob := registerAccount(t, ts, "Bob", "correct horse battery")
	cara := registerAccount(t, ts, "Cara", "correct horse battery")
	seedRunWeb(t, st, alice, bob, cara)
	client := ts.Client()

	resp := get(t, client, ts.URL+"/api/run?mode=run")
	text := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("run API: %d %s", resp.StatusCode, text)
	}
	var api runAPIResponse
	if err := json.Unmarshal([]byte(text), &api); err != nil {
		t.Fatalf("run API JSON: %v: %s", err, text)
	}
	if api.Mode != store.RunMode || len(api.Maps) != 1 || len(api.Leaderboard) != 3 {
		t.Fatalf("run API response: %+v", api)
	}
	want := []struct {
		name                         string
		points, gold, silver, bronze int
	}{
		{"Alice", 3, 1, 0, 0},
		{"Bob", 2, 0, 1, 0},
		{"Cara", 1, 0, 0, 1},
	}
	for i, entry := range api.Leaderboard {
		w := want[i]
		if entry.Account.Username != w.name || entry.Points != w.points || entry.Gold != w.gold ||
			entry.Silver != w.silver || entry.Bronze != w.bronze {
			t.Fatalf("run API entry %d: %+v", i, entry)
		}
	}

	resp = get(t, client, ts.URL+"/api/run?mode=run&map=ctf_Guardian")
	text = body(t, resp)
	var board store.RunMapBoard
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("run map API: %d %s", resp.StatusCode, text)
	}
	if err := json.Unmarshal([]byte(text), &board); err != nil {
		t.Fatalf("run map JSON: %v: %s", err, text)
	}
	if board.Revision != 1 || len(board.Entries) != 3 || board.Entries[0].Medal != "gold" ||
		board.Entries[0].Account.Username != "Alice" || board.Entries[0].Ticks != 1000 {
		t.Fatalf("run map board: %+v", board)
	}

	resp = get(t, client, ts.URL+"/leaderboard/run")
	text = body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("run page: %d", resp.StatusCode)
	}
	for _, want := range []string{"Run", "Rope Run", "Global ranking", "Gold", "Alice", "Bob", "Cara", "16.667"} {
		if !strings.Contains(text, want) {
			t.Errorf("run page missing %q", want)
		}
	}
	if strings.Contains(text, "{{") || strings.Contains(text, "%!") {
		t.Error("run page template output looks unfinished")
	}

	// The player's profile carries their current medals, place and points.
	resp = get(t, client, ts.URL+"/player/Alice")
	text = body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("run player page: %d", resp.StatusCode)
	}
	for _, want := range []string{"Run mini-games", "Run points", "Gold (1st)", "16.667", "Rope Run points"} {
		if !strings.Contains(text, want) {
			t.Errorf("run player page missing %q", want)
		}
	}
	if strings.Contains(text, "{{") || strings.Contains(text, "%!") {
		t.Error("run player template output looks unfinished")
	}

	// Rope Run has a route but no times yet: the empty state, not the Run board.
	resp = get(t, client, ts.URL+"/leaderboard/rope")
	text = body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("rope page: %d", resp.StatusCode)
	}
	if !strings.Contains(text, "No ranked Rope Run times yet.") || !strings.Contains(text, "No times on Guardian yet.") {
		t.Errorf("rope page should show its empty states: %s", text)
	}

	resp = get(t, client, ts.URL+"/api/run?mode=bad")
	body(t, resp)
	if resp.StatusCode != http.StatusBadRequest {
		t.Errorf("invalid mode: status %d", resp.StatusCode)
	}
}
