package web

import (
	"strings"
	"testing"
)

func TestOverallStatsPageAndProfileWeaponBreakdowns(t *testing.T) {
	ts, _, st := newTestServer(t)
	base := ts.URL
	guest := ts.Client()
	alice := registerAccount(t, ts, "Alice", "correct horse battery")
	now := int64(1_800_000_000)
	mustExec := func(sql string, args ...any) {
		t.Helper()
		if _, err := st.DB().Exec(sql, args...); err != nil {
			t.Fatalf("%s: %v", sql, err)
		}
	}
	mustExec(`INSERT INTO matches (id, started_at, ended_at, status, winner_team) VALUES (1, ?, ?, 'completed', 'alpha')`, now, now+600)
	mustExec(`INSERT INTO match_maps (match_id, map_number, map_name, winner_team, ended_at) VALUES (1, 1, 'ctf_Guardian', 'alpha', ?)`, now+600)
	mustExec(`INSERT INTO player_map_stats (match_id, map_number, account_id, team, kills, deaths, damage_dealt, damage_taken, captures) VALUES (1, 1, ?, 'alpha', 8, 4, 400, 250, 2)`, alice.Account.ID)
	mustExec(`INSERT INTO gather_weapon_stats (match_id, map_number, account_id, weapon, shots_fired, shots_hit, damage_dealt, kills, headshots) VALUES (1, 1, ?, 'AK-74', 50, 25, 300, 5, 2)`, alice.Account.ID)
	mustExec(`INSERT INTO deathmatch_rounds (id, map_name, started_at, ended_at, duration_seconds, reason) VALUES (1, 'Rok', ?, ?, 600, 'time')`, now, now+600)
	mustExec(`INSERT INTO deathmatch_stats (round_id, account_id, username, kills, deaths, won, damage_dealt, damage_taken, shots_fired, shots_hit) VALUES (1, ?, 'Alice', 4, 2, 1, 200, 100, 20, 10)`, alice.Account.ID)
	mustExec(`INSERT INTO deathmatch_weapon_stats (round_id, account_id, weapon, shots_fired, shots_hit, damage_dealt, kills, headshots) VALUES (1, ?, 'USSOCOM', 20, 10, 200, 4, 1)`, alice.Account.ID)

	resp := get(t, guest, base+"/stats")
	page := body(t, resp)
	if resp.StatusCode != 200 || strings.Contains(page, "{{") || strings.Contains(page, "%!") {
		t.Fatalf("stats page: %d %s", resp.StatusCode, page)
	}
	for _, want := range []string{
		"Weapon and map stats", "Gather weapons", "Gather maps", "Deathmatch weapons", "Deathmatch maps",
		"AK-74", "Guardian", "Rok", "USSOCOM", ">5<", ">8<",
	} {
		if !strings.Contains(page, want) {
			t.Errorf("stats page missing %q", want)
		}
	}
	resp = get(t, guest, base+"/api/stats")
	text := body(t, resp)
	for _, want := range []string{`"gather":{"maps":[`, `"weapons":[`, `"deathmatch":{"maps":[`, `"AK-74"`, `"USSOCOM"`, `"ctf_Guardian"`, `"Rok"`} {
		if !strings.Contains(text, want) {
			t.Errorf("/api/stats missing %q: %s", want, text)
		}
	}
	resp = get(t, guest, base+"/player/Alice")
	profile := body(t, resp)
	for _, want := range []string{"Gather weapons", "Gather maps", "AK-74", "Deathmatch weapons", "Deathmatch maps", "USSOCOM", "Guardian", "Rok"} {
		if !strings.Contains(profile, want) {
			t.Errorf("player page missing %q", want)
		}
	}
}
