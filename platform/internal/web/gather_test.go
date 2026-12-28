package web

import (
	"context"
	"net/http"
	"strings"
	"testing"
)

func TestGatherPageWithMapStatsAndHeatmap(t *testing.T) {
	ts, _, st := newTestServer(t)
	base := ts.URL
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
	exec(`INSERT INTO match_players (match_id, account_id, username, team, captain, mmr_before, mmr_after) VALUES (1, ?, '>K< Alice', 'alpha', 1, 1000, 1016), (1, ?, 'NT \\ Bob', 'bravo', 1, 1000, 984)`, alice.ID, bob.ID)
	exec(`INSERT INTO match_maps (match_id, map_number, map_name, pick_team, pick_kind, winner_team, alpha_caps, bravo_caps, duration_seconds, ended_at) VALUES (1, 1, 'ctf_Guardian', 'alpha', 'pick', 'alpha', 10, 4, 420, ?)`, now+600)
	exec(`INSERT INTO player_map_stats (match_id, map_number, account_id, team, kills, deaths, assists, damage_dealt, damage_taken, captures, flag_grabs, flag_returns, headshots, shots_fired, shots_hit) VALUES (1, 1, ?, 'alpha', 8, 2, 1, 1200, 500, 2, 3, 1, 4, 40, 20), (1, 1, ?, 'bravo', 2, 8, 0, 500, 1200, 0, 1, 0, 1, 30, 9)`, alice.ID, bob.ID)
	exec(`INSERT INTO match_map_events (match_id, map_number, account_id, kind, x, y) VALUES (1, 1, ?, 'kill', -140.5, 25.5), (1, 1, ?, 'capture', 40, -15)`, alice.ID, bob.ID)

	client := ts.Client()
	resp := get(t, client, ts.URL+"/gather/1")
	page := body(t, resp)
	if resp.StatusCode != 200 {
		t.Fatalf("/gather/1: %d %s", resp.StatusCode, page)
	}
	for _, want := range []string{
		"Gather #1", "Alpha wins", "Guardian", "Alice", "Bob", "Alice", "captain",
		"heat-panel", "heat-team", "Alpha", "Bravo", "Kills + assists", "Captures", "data-kind=\"kill\"", "data-team=\"alpha\"", "data-team=\"bravo\"",
		"/static/maps/ctf_Guardian.svg", "1.2k", "7:00", "20%",
		"radialGradient id=\"heat-dot-1-kill\"", "fill=\"url(#heat-dot-1-kill)\"", "#ff2b2b", "#23f09a", "Kill / assist",
		"href=\"/player/Alice\"", "href=\"/player/Bob\"",
	} {
		if !strings.Contains(page, want) {
			t.Errorf("/gather/1 missing %q", want)
		}
	}
	if strings.Contains(page, "{{") || strings.Contains(page, "%!") || strings.Contains(page, ">K< Alice") || strings.Contains(page, "NT \\ Bob") {
		t.Error("gather page has unfinished output or a raw clan-tag profile link")
	}

	if err := st.SetProfilePrivacy(ctx, bob.ID, "private"); err != nil {
		t.Fatal(err)
	}
	resp = get(t, client, base+"/gather/1")
	privateGather := body(t, resp)
	if resp.StatusCode != http.StatusOK || !strings.Contains(privateGather, "privacy-lock") ||
		!strings.Contains(privateGather, "The heatmap is hidden") ||
		strings.Contains(privateGather, `data-kind="kill"`) ||
		strings.Contains(privateGather, "/static/maps/ctf_Guardian.svg") {
		t.Fatalf("private gather stats or heatmap were exposed: %d %s", resp.StatusCode, privateGather)
	}

	svg := get(t, client, ts.URL+"/static/maps/ctf_Guardian.svg")
	if svg.StatusCode != 200 {
		t.Fatalf("map svg: %d", svg.StatusCode)
	}
	svgBody := body(t, svg)
	for _, want := range []string{`fill="#8c8c8c"`, `fill="#000000"`, `<polygon`} {
		if !strings.Contains(svgBody, want) {
			t.Errorf("map svg missing %q", want)
		}
	}
	if strings.Contains(svgBody, "linearGradient") || strings.Contains(svgBody, "rgb(") {
		t.Error("map svg still has textured/coloured polygon styling")
	}

	listResp := get(t, client, ts.URL+"/gathers")
	listPage := body(t, listResp)
	if listResp.StatusCode != 200 {
		t.Fatalf("/gathers: %d", listResp.StatusCode)
	}
	for _, want := range []string{
		"Completed gathers", "Gathers", "Gather #1", "/gather/1", "Guardian",
		"Alpha", "Bravo", "Alice", "Bob", "View gather", "Alpha 1 – 0 Bravo",
	} {
		if !strings.Contains(listPage, want) {
			t.Errorf("/gathers missing %q", want)
		}
	}
	// A drawn map says just "Draw", never "Draw won".
	exec(`INSERT INTO matches (id, started_at, ended_at, status, alpha_wins, bravo_wins, drawn_maps, maps_played, winner_team) VALUES (2, ?, ?, 'completed', 0, 0, 1, 1, 'draw')`, now, now+300)
	exec(`INSERT INTO match_maps (match_id, map_number, map_name, pick_team, pick_kind, winner_team, alpha_caps, bravo_caps, duration_seconds, ended_at) VALUES (2, 1, 'ctf_Ash', 'alpha', 'pick', 'draw', 7, 7, 300, ?)`, now+300)
	drawResp := get(t, client, ts.URL+"/gather/2")
	drawPage := body(t, drawResp)
	if drawResp.StatusCode != 200 {
		t.Fatalf("/gather/2: %d", drawResp.StatusCode)
	}
	if !strings.Contains(drawPage, ">Draw</span>") || strings.Contains(drawPage, "Draw won") {
		t.Error("/gather/2 should label a drawn map as Draw, not Draw won")
	}
	listResp = get(t, client, ts.URL+"/gathers")
	listPage = body(t, listResp)
	if !strings.Contains(listPage, ">Draw</span>") || strings.Contains(listPage, "Draw won") {
		t.Error("/gathers should label a drawn gather as Draw, not Draw won")
	}

	resp = get(t, client, ts.URL+"/gather/999")
	if resp.StatusCode != 404 {
		t.Errorf("missing gather: %d", resp.StatusCode)
	}
	body(t, resp)
}

func TestGathersPagePagination(t *testing.T) {
	ts, _, st := newTestServer(t)
	ctx := context.Background()
	now := int64(1_800_000_000)
	alice, err := st.CreateAccount(ctx, "Alice", "hash", now)
	if err != nil {
		t.Fatal(err)
	}
	for i := 1; i <= 30; i++ {
		id := int64(i)
		if _, err := st.DB().ExecContext(ctx, `INSERT INTO matches (id, started_at, ended_at, status, alpha_wins, bravo_wins, maps_played, winner_team) VALUES (?, ?, ?, 'completed', 1, 0, 1, 'alpha')`, id, now+id, now+id+300); err != nil {
			t.Fatal(err)
		}
		if _, err := st.DB().ExecContext(ctx, `INSERT INTO match_players (match_id, account_id, username, team, captain, mmr_before, mmr_after) VALUES (?, ?, 'Alice', 'alpha', 1, 1000, 1000)`, id, alice.ID); err != nil {
			t.Fatal(err)
		}
	}
	client := ts.Client()
	first := get(t, client, ts.URL+"/gathers")
	firstPage := body(t, first)
	for _, want := range []string{"Gather #30", "Gather #6", "Page 1 of 2", "Next"} {
		if !strings.Contains(firstPage, want) {
			t.Errorf("/gathers page 1 missing %q", want)
		}
	}
	if strings.Contains(firstPage, "Gather #5\"") {
		t.Error("/gathers page 1 unexpectedly contains gather #5")
	}
	second := get(t, client, ts.URL+"/gathers?page=2")
	secondPage := body(t, second)
	for _, want := range []string{"Gather #5", "Gather #1", "Page 2 of 2", "Previous"} {
		if !strings.Contains(secondPage, want) {
			t.Errorf("/gathers page 2 missing %q", want)
		}
	}
}
