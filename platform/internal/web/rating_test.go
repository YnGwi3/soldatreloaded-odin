package web

import (
	"encoding/json"
	"strings"
	"testing"

	"soldatreloaded/platform/internal/store"
)

// The leaderboard is compact and ordered by the soldat-stats-web score, shows averages
// per counted round, and the API/profile/gather pages expose the same rating.
func TestScoreLeaderboardProfileAndGatherPages(t *testing.T) {
	ts, _, st := newTestServer(t)
	base := ts.URL
	client := ts.Client()
	alice := registerAccount(t, ts, "Alice", "correct horse battery")
	bob := registerAccount(t, ts, "Bob", "correct horse battery")
	now := int64(1_800_000_000)
	exec := func(sql string, args ...any) {
		t.Helper()
		if _, err := st.DB().Exec(sql, args...); err != nil {
			t.Fatalf("%s: %v", sql, err)
		}
	}
	exec(`INSERT INTO matches (id, started_at, ended_at, status, alpha_wins, bravo_wins, maps_played, winner_team) VALUES (1, ?, ?, 'completed', 2, 0, 2, 'alpha')`, now, now+1200)
	exec(`INSERT INTO match_players (match_id, account_id, username, team, captain, mmr_before, mmr_after) VALUES (1, ?, 'Alice', 'alpha', 1, 1000, 1016), (1, ?, 'Bob', 'bravo', 1, 1000, 984)`, alice.Account.ID, bob.Account.ID)
	for m := 1; m <= 2; m++ {
		exec(`INSERT INTO match_maps (match_id, map_number, map_name, pick_team, pick_kind, winner_team, alpha_caps, bravo_caps, duration_seconds, ended_at) VALUES (1, ?, 'ctf_Guardian', 'alpha', 'pick', 'alpha', 5, 2, 600, ?)`, m, now+600*int64(m))
		exec(`INSERT INTO player_map_stats (match_id, map_number, account_id, team, kills, deaths, damage_dealt, damage_taken, captures, flag_grabs, flag_returns, shots_fired, shots_hit, clean_caps, flag_carry_seconds, carrier_kills, covering_kills, return_value) VALUES
			(1, ?, ?, 'alpha', 8, 3, 700, 200, 2, 3, 1, 20, 12, 1, 80, 1, 1, 0.5),
			(1, ?, ?, 'bravo', 2, 8, 200, 700, 0, 0, 0, 20, 5, 0, 10, 0, 0, 0)`, m, alice.Account.ID, m, bob.Account.ID)
	}

	resp := get(t, client, base+"/api/leaderboard")
	text := body(t, resp)
	var board struct {
		Players []struct {
			Account store.Account `json:"account"`
			Stats   store.Stats   `json:"stats"`
		} `json:"players"`
	}
	if resp.StatusCode != 200 || json.Unmarshal([]byte(text), &board) != nil {
		t.Fatalf("/api/leaderboard: %d %s", resp.StatusCode, text)
	}
	if len(board.Players) != 2 || board.Players[0].Account.Username != "Alice" ||
		board.Players[0].Stats.Rating.Rounds != 2 ||
		board.Players[0].Stats.PerRound.Kills != 8 ||
		board.Players[0].Stats.PerRound.Captures != 2 ||
		board.Players[0].Stats.PerRound.DamageDealt != 700 {
		t.Fatalf("leaderboard players: %+v", board.Players)
	}
	if !(board.Players[0].Stats.Rating.Score > board.Players[1].Stats.Rating.Score) {
		t.Fatalf("Alice should top the score board: %+v", board.Players)
	}
	for _, want := range []string{`"rating":{`, `"per_round":{`, `"score":`, `"rounds":2`} {
		if !strings.Contains(text, want) {
			t.Errorf("leaderboard API missing %q: %s", want, text)
		}
	}

	resp = get(t, client, base+"/leaderboard")
	page := body(t, resp)
	for _, want := range []string{
		`<th class="num">Gathers</th>`, `<th class="num">MMR</th>`, `<th class="num">Score</th>`,
		`<th class="num">Honour</th>`, `<th class="num">W–D–L</th>`,
		`<th class="num">Damage score</th>`, `<th class="num">Objective score</th>`,
		`href="/leaderboard/expanded"`, `Ordered by <strong>MMR</strong>`,
	} {
		if !strings.Contains(page, want) {
			t.Errorf("leaderboard page missing %q", want)
		}
	}
	for _, gone := range []string{`<th class="num">DMG/R</th>`, `<th class="num">CAP/R</th>`, `<th class="num">K/D</th>`} {
		if strings.Contains(page, gone) {
			t.Errorf("leaderboard still has a de-collapsed column %q", gone)
		}
	}
	aliceAt := strings.Index(page, `href="/player/Alice"`)
	bobAt := strings.Index(page, `href="/player/Bob"`)
	if aliceAt < 0 || bobAt < 0 {
		t.Errorf("leaderboard player links: alice=%d bob=%d", aliceAt, bobAt)
	}

	resp = get(t, client, base+"/leaderboard/expanded")
	expanded := body(t, resp)
	for _, want := range []string{
		"<h1>Expanded stats</h1>", "<th class=\"num\">K/R</th>", "<th class=\"num\">Dmg ratio</th>",
		"<th class=\"num\">Clean/R</th>", "<th class=\"num\">Carry/R (s)</th>",
		"<th class=\"num\">Carrier kills/R</th>", "<th class=\"num\">Covering/R</th>", "Alice",
	} {
		if !strings.Contains(expanded, want) {
			t.Errorf("expanded stats page missing %q", want)
		}
	}

	resp = get(t, client, base+"/player/Alice")
	profile := body(t, resp)
	for _, want := range []string{
		"<span>Score</span>", "<h2>Per round</h2>", "Rating lanes (damage / objective)",
		"Clean caps / carrier kills / covering kills", "8.0 kills", "700", "DMG/R",
	} {
		if !strings.Contains(profile, want) {
			t.Errorf("player page missing %q", want)
		}
	}

	resp = get(t, client, base+"/gather/1")
	gather := body(t, resp)
	for _, want := range []string{`<th class="num">Score</th>`, `Clean`, `Carry`, `Alice`} {
		if !strings.Contains(gather, want) {
			t.Errorf("gather page missing %q", want)
		}
	}
}
