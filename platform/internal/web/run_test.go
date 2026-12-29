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

	resp = get(t, client, ts.URL+"/leaderboard/run-mode")
	text = body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("run-mode page: %d", resp.StatusCode)
	}
	for _, want := range []string{
		"Leaderboards", "<h2>run-mode</h2>", ">ctf-gather</a>", ">dm</a>",
		">run-mode</a>", ">rope-mode</a>", ">ssm</a>",
		"Global ranking", "Gold", "Alice", "Bob", "Cara", "16.667",
		`href="/leaderboard/run-mode?map=ctf_Guardian"`,
	} {
		if !strings.Contains(text, want) {
			t.Errorf("run-mode page missing %q", want)
		}
	}
	for _, gone := range []string{">Run</a>", "Rope Run", `href="/leaderboard/run"`, `href="/leaderboard/rope"`} {
		if strings.Contains(text, gone) {
			t.Errorf("run-mode page still has old label or link %q", gone)
		}
	}
	if strings.Contains(text, "{{") || strings.Contains(text, "%!") {
		t.Error("run-mode page template output looks unfinished")
	}

	// The player's profile carries their current medals, place and points.
	resp = get(t, client, ts.URL+"/player/Alice")
	text = body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("run player page: %d", resp.StatusCode)
	}
	for _, want := range []string{
		"run-mode mini-games", "run-mode points", "Gold (1st)", "16.667", "rope-mode points",
		`href="/leaderboard/run-mode"`, `href="/leaderboard/rope-mode"`,
		"<h3>run-mode</h3>",
	} {
		if !strings.Contains(text, want) {
			t.Errorf("run player page missing %q", want)
		}
	}
	for _, gone := range []string{"Run mini-games", "Rope Run", `href="/leaderboard/run"`, `href="/leaderboard/rope"`} {
		if strings.Contains(text, gone) {
			t.Errorf("run player page still has old label or link %q", gone)
		}
	}
	if strings.Contains(text, "{{") || strings.Contains(text, "%!") {
		t.Error("run player template output looks unfinished")
	}

	// rope-mode has a route but no times yet: the empty state, not the run-mode board.
	resp = get(t, client, ts.URL+"/leaderboard/rope-mode")
	text = body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("rope-mode page: %d", resp.StatusCode)
	}
	if !strings.Contains(text, "<h2>rope-mode</h2>") || !strings.Contains(text, "No ranked rope-mode times yet.") || !strings.Contains(text, "No times on Guardian yet.") {
		t.Errorf("rope-mode page should show its empty states: %s", text)
	}
	if strings.Contains(text, "Alice") || strings.Contains(text, "16.667") {
		t.Error("rope-mode page rendered the run-mode times")
	}
	if !strings.Contains(text, `href="/leaderboard/rope-mode?map=ctf_Guardian"`) {
		t.Error("rope-mode page map selector does not link to the rope-mode tab")
	}

	resp = get(t, client, ts.URL+"/api/run?mode=bad")
	body(t, resp)
	if resp.StatusCode != http.StatusBadRequest {
		t.Errorf("invalid mode: status %d", resp.StatusCode)
	}
}
