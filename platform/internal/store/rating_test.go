package store

import (
	"context"
	"math"
	"testing"
)

type ratingSeedPlayer struct {
	name                                    string
	team                                    string
	kills, deaths                           int
	damage, taken                           int
	captures, clean, grabs, throws, returns int
	carrier, covering, carry                int
	returnValue                             float64
}

func seedRatingHistory(t *testing.T, st *Store, players []ratingSeedPlayer, maps int) (map[string]Account, map[string]int64) {
	t.Helper()
	ctx := context.Background()
	now := int64(1_800_000_000)
	accounts := make(map[string]Account)
	ids := make(map[string]int64)
	for _, p := range players {
		a, err := st.CreateAccount(ctx, p.name, "hash", now)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := st.DB().ExecContext(ctx, `UPDATE accounts SET mmr = ? WHERE id = ?`, 1000+len(accounts)*25, a.ID); err != nil {
			t.Fatal(err)
		}
		accounts[p.name] = a
		ids[p.name] = a.ID
	}
	mustExec := func(sql string, args ...any) {
		t.Helper()
		if _, err := st.DB().ExecContext(ctx, sql, args...); err != nil {
			t.Fatalf("%s: %v", sql, err)
		}
	}
	mustExec(`INSERT INTO matches (id, started_at, ended_at, status, alpha_wins, bravo_wins, maps_played, winner_team) VALUES (1, ?, ?, 'completed', 1, 0, ?, 'alpha')`, now, now+1200, maps)
	for _, p := range players {
		mustExec(`INSERT INTO match_players (match_id, account_id, username, team, captain, mmr_before, mmr_after) VALUES (1, ?, ?, ?, 0, 1000, 1000)`,
			ids[p.name], p.name, p.team)
	}
	for m := 1; m <= maps; m++ {
		mustExec(`INSERT INTO match_maps (match_id, map_number, map_name, pick_team, pick_kind, winner_team, alpha_caps, bravo_caps, duration_seconds, ended_at) VALUES (1, ?, 'ctf_Guardian', 'alpha', 'pick', 'alpha', 5, 3, 600, ?)`, m, now+600*int64(m))
		for _, p := range players {
			mustExec(`INSERT INTO player_map_stats
				(match_id, map_number, account_id, team, kills, deaths, assists, damage_dealt, damage_taken,
				 captures, flag_grabs, flag_returns, flag_drops, flag_throws, headshots, shots_fired, shots_hit,
				 clean_caps, flag_carry_seconds, carrier_kills, covering_kills, return_value)
				VALUES (1, ?, ?, ?, ?, ?, 0, ?, ?, ?, ?, ?, 0, ?, 0, 20, 10, ?, ?, ?, ?, ?)`,
				m, ids[p.name], p.team, p.kills, p.deaths, p.damage, p.taken,
				p.captures, p.grabs, p.returns, p.throws,
				p.clean, p.carry, p.carrier, p.covering, p.returnValue)
		}
	}
	return accounts, ids
}

// The two-lane score rates a dominant all-rounder above a weak player, keeps every
// per-round score on the 1-10 scale, and reports averages per counted map rather than
// career totals. The leaderboard follows that score.
func TestRatingAndPerRoundStats(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	players := []ratingSeedPlayer{
		{"Alice", "alpha", 10, 3, 600, 200, 2, 1, 3, 1, 1, 1, 2, 120, 1.0},
		{"Bob", "alpha", 6, 5, 400, 300, 1, 0, 2, 1, 1, 0, 1, 60, 0.5},
		{"Carol", "alpha", 4, 6, 300, 320, 0, 0, 1, 0, 1, 0, 0, 20, 0.2},
		{"Dave", "bravo", 5, 5, 350, 300, 1, 0, 2, 0, 0, 0, 0, 40, 0.0},
		{"Eve", "bravo", 3, 7, 280, 340, 0, 0, 1, 0, 0, 0, 0, 10, 0.0},
		{"Frank", "bravo", 1, 9, 150, 450, 0, 0, 0, 0, 0, 0, 0, 0, 0.0},
	}
	accounts, _ := seedRatingHistory(t, st, players, 2)

	alice, err := st.StatsFor(ctx, accounts["Alice"].ID)
	if err != nil {
		t.Fatal(err)
	}
	if alice.MapsPlayed != 2 || alice.Kills != 20 || alice.DamageDealt != 1200 {
		t.Fatalf("Alice totals: %+v", alice)
	}
	if alice.PerRound.Rounds != 2 || alice.PerRound.Kills != 10 || alice.PerRound.DamageDealt != 600 ||
		alice.PerRound.Captures != 2 || alice.PerRound.CleanCaps != 1 ||
		alice.PerRound.FlagCarrySeconds != 120 || alice.PerRound.CarrierKills != 1 ||
		alice.PerRound.CoveringKills != 2 || alice.PerRound.ReturnValue != 1 ||
		alice.PerRound.FlagGrabs != 3 || alice.PerRound.FlagReturns != 1 {
		t.Fatalf("Alice per-round averages: %+v", alice.PerRound)
	}
	if alice.Rating.Rounds != 2 || alice.Rating.Score < 1 || alice.Rating.Score > 10 ||
		alice.Rating.DamageLane < 1 || alice.Rating.DamageLane > 10 ||
		alice.Rating.ObjectiveLane < 1 || alice.Rating.ObjectiveLane > 10 {
		t.Fatalf("Alice rating: %+v", alice.Rating)
	}
	if alice.Rating.Profile != "all-round" && alice.Rating.Profile != "balanced" &&
		alice.Rating.Profile != "damage" && alice.Rating.Profile != "objective" &&
		alice.Rating.Profile != "flag runner" && alice.Rating.Profile != "defender" &&
		alice.Rating.Profile != "support" {
		t.Fatalf("Alice profile: %q", alice.Rating.Profile)
	}
	if alice.Rating.Style != alice.Rating.Profile {
		t.Fatalf("Style alias %q != Profile %q", alice.Rating.Style, alice.Rating.Profile)
	}
	if !alice.Rating.Provisional {
		t.Fatal("two rounds should be marked provisional")
	}
	if alice.Rating.MVPs != 1 {
		t.Fatalf("Alice should be MVP of the gather once (best average score), got %d", alice.Rating.MVPs)
	}

	frank, err := st.StatsFor(ctx, accounts["Frank"].ID)
	if err != nil {
		t.Fatal(err)
	}
	if !(alice.Rating.Score > frank.Rating.Score) {
		t.Fatalf("Alice (%v) should outscore Frank (%v)", alice.Rating.Score, frank.Rating.Score)
	}
	if frank.Rating.MVPs != 0 {
		t.Fatalf("Frank should not have a gather MVP, got %d", frank.Rating.MVPs)
	}

	board, err := st.GatherLeaderboard(ctx, 10)
	if err != nil {
		t.Fatal(err)
	}
	if len(board) != len(players) {
		t.Fatalf("leaderboard order: %+v", board)
	}
	for i := 1; i < len(board); i++ {
		if board[i-1].Account.MMR < board[i].Account.MMR {
			t.Fatalf("leaderboard not ordered by MMR at %d: %+v", i, board)
		}
	}
	foundAlice := false
	for _, entry := range board {
		if entry.Account.Username == "Alice" {
			foundAlice = true
			if entry.Stats.Rating.Score != alice.Rating.Score || entry.Stats.PerRound.Kills != 10 {
				t.Fatalf("leaderboard Alice entry: %+v", entry)
			}
		}
	}
	if !foundAlice {
		t.Fatalf("leaderboard missing Alice: %+v", board)
	}

	// An account with no counted round keeps zeroes, not a NaN or a 5.5 default.
	empty, err := st.CreateAccount(ctx, "Empty", "hash", 1_800_000_000)
	if err != nil {
		t.Fatal(err)
	}
	noStats, err := st.StatsFor(ctx, empty.ID)
	if err != nil {
		t.Fatal(err)
	}
	if noStats.Rating != (Rating{}) || noStats.PerRound != (PerRound{}) ||
		math.IsNaN(noStats.Rating.Score) || noStats.Rating.Rounds != 0 {
		t.Fatalf("empty account stats: %+v", noStats)
	}
}

func TestRatingProfiles(t *testing.T) {
	cases := []struct {
		name                                         string
		damage, objective, offense, defense, support float64
		want                                         string
	}{
		{"all-round", 0.5, 0.5, 0.8, 0.1, 0.1, "all-round"},
		{"flag runner", 0.1, 0.1, 0.8, 0.0, 0.0, "flag runner"},
		{"defender", 0.1, 0.1, 0.2, 0.8, 0.1, "defender"},
		{"support", 0.1, 0.1, 0.1, 0.2, 0.8, "support"},
		{"damage", 0.6, 0.1, 0.1, 0.1, 0.1, "damage"},
		{"objective", 0.1, 0.6, 0.1, 0.1, 0.1, "objective"},
		{"balanced", 0.1, 0.1, 0.1, 0.1, 0.1, "balanced"},
	}
	for _, tc := range cases {
		if got := ratingProfile(tc.damage, tc.objective, tc.offense, tc.defense, tc.support); got != tc.want {
			t.Errorf("%s: got %q", tc.name, got)
		}
	}
}
