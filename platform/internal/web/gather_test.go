package web

import (
	"context"
	"strings"
	"testing"
)

func TestGatherPageWithMapStatsAndHeatmap(t *testing.T) {
	ts, _, st := newTestServer(t)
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
	exec := func(sql string, args ...any) {
		t.Helper()
		if _, err := st.DB().ExecContext(ctx, sql, args...); err != nil {
			t.Fatalf("%s: %v", sql, err)
		}
	}
	exec(`INSERT INTO matches (id, started_at, ended_at, status, alpha_wins, bravo_wins, maps_played, winner_team) VALUES (1, ?, ?, 'completed', 1, 0, 1, 'alpha')`, now, now+600)
	exec(`INSERT INTO match_players (match_id, account_id, username, team, captain, mmr_before, mmr_after) VALUES (1, ?, 'Alice', 'alpha', 1, 1000, 1016), (1, ?, 'Bob', 'bravo', 1, 1000, 984)`, alice.ID, bob.ID)
	exec(`INSERT INTO match_maps (match_id, map_number, map_name, pick_team, pick_kind, winner_team, alpha_caps, bravo_caps, duration_seconds, ended_at) VALUES (1, 1, 'ctf_Guardian', 'alpha', 'pick', 'alpha', 10, 4, 420, ?)`, now+600)
	exec(`INSERT INTO player_map_stats (match_id, map_number, account_id, team, kills, deaths, assists, damage_dealt, damage_taken, captures, flag_grabs, flag_returns, headshots, shots_fired, shots_hit) VALUES (1, 1, ?, 'alpha', 8, 2, 1, 1200, 500, 2, 3, 1, 4, 40, 20), (1, 1, ?, 'bravo', 2, 8, 0, 500, 1200, 0, 1, 0, 1, 30, 9)`, alice.ID, bob.ID)
	exec(`INSERT INTO match_map_events (match_id, map_number, account_id, kind, x, y) VALUES (1, 1, ?, 'kill', -140.5, 25.5), (1, 1, ?, 'capture', 40, -15)`, alice.ID, bob.ID)

	client := ts.Client()
	resp := get(t, client, ts.URL+"/gather/1")
	page := body(t, resp)
	if resp.StatusCode != 200 {
		t.Fatalf("/gather/1: %d", resp.StatusCode)
	}
	for _, want := range []string{
		"Gather #1", "Alpha wins", "Guardian", "Alice", "Bob", "Alice", "captain",
		"heat-panel", "All players", "Kills", "Captures", "data-kind=\"kill\"",
		"/static/maps/ctf_Guardian.svg", "1200", "7:00", "50%", "20%",
	} {
		if !strings.Contains(page, want) {
			t.Errorf("/gather/1 missing %q", want)
		}
	}
	if strings.Contains(page, "{{") || strings.Contains(page, "%!") {
		t.Error("gather template output looks unfinished")
	}

	svg := get(t, client, ts.URL+"/static/maps/ctf_Guardian.svg")
	if svg.StatusCode != 200 {
		t.Fatalf("map svg: %d", svg.StatusCode)
	}
	body(t, svg)
	resp = get(t, client, ts.URL+"/gather/999")
	if resp.StatusCode != 404 {
		t.Errorf("missing gather: %d", resp.StatusCode)
	}
	body(t, resp)
}
