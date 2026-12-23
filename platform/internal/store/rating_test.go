package store

import (
	"context"
	"fmt"
	"math"
	"strings"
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

type leaderboardSeed struct {
	player ratingSeedPlayer
	mmr    int
	// round is false for a player who played the gather (a match_players row) but has no
	// counted map row, so their rating has zero rounds.
	round bool
}

// seedLeaderboardGather writes one completed gather with the given players and stats.
func seedLeaderboardGather(t *testing.T, st *Store, seeds []leaderboardSeed, maps int) map[string]Account {
	t.Helper()
	ctx := context.Background()
	now := int64(1_800_000_000)
	accounts := make(map[string]Account, len(seeds))
	for _, s := range seeds {
		a, err := st.CreateAccount(ctx, s.player.name, "hash", now)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := st.DB().ExecContext(ctx, `UPDATE accounts SET mmr = ? WHERE id = ?`, s.mmr, a.ID); err != nil {
			t.Fatal(err)
		}
		a.MMR = s.mmr
		accounts[s.player.name] = a
	}
	exec := func(sql string, args ...any) {
		t.Helper()
		if _, err := st.DB().ExecContext(ctx, sql, args...); err != nil {
			t.Fatalf("%s: %v", sql, err)
		}
	}
	exec(`INSERT INTO matches (id, started_at, ended_at, status, alpha_wins, bravo_wins, maps_played, winner_team) VALUES (1, ?, ?, 'completed', 1, 0, ?, 'alpha')`, now, now+1200, maps)
	for _, s := range seeds {
		exec(`INSERT INTO match_players (match_id, account_id, username, team, captain, mmr_before, mmr_after) VALUES (1, ?, ?, ?, 0, ?, ?)`,
			accounts[s.player.name].ID, s.player.name, s.player.team, s.mmr, s.mmr)
	}
	for m := 1; m <= maps; m++ {
		exec(`INSERT INTO match_maps (match_id, map_number, map_name, pick_team, pick_kind, winner_team, alpha_caps, bravo_caps, duration_seconds, ended_at) VALUES (1, ?, 'ctf_Guardian', 'alpha', 'pick', 'alpha', 5, 3, 600, ?)`, m, now+600*int64(m))
		for _, s := range seeds {
			if !s.round {
				continue
			}
			p := s.player
			exec(`INSERT INTO player_map_stats
				(match_id, map_number, account_id, team, kills, deaths, assists, damage_dealt, damage_taken,
				 captures, flag_grabs, flag_returns, flag_drops, flag_throws, headshots, shots_fired, shots_hit,
				 clean_caps, flag_carry_seconds, carrier_kills, covering_kills, return_value)
				VALUES (1, ?, ?, ?, ?, ?, 0, ?, ?, ?, ?, ?, 0, ?, 0, 20, 10, ?, ?, ?, ?, ?)`,
				m, accounts[p.name].ID, p.team, p.kills, p.deaths, p.damage, p.taken,
				p.captures, p.grabs, p.returns, p.throws,
				p.clean, p.carry, p.carrier, p.covering, p.returnValue)
		}
	}
	return accounts
}

func leaderboardNames(board []RatedAccount) []string {
	names := make([]string, len(board))
	for i, e := range board {
		names[i] = e.Account.Username
	}
	return names
}

func wantLeaderboardOrder(t *testing.T, label string, board []RatedAccount, want ...string) {
	t.Helper()
	got := leaderboardNames(board)
	if strings.Join(got, ",") != strings.Join(want, ",") {
		t.Errorf("%s order = %v, want %v", label, got, want)
	}
}

func TestGatherLeaderboardSortOrders(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	strong := func(name, team string) ratingSeedPlayer {
		return ratingSeedPlayer{name, team, 12, 2, 900, 200, 3, 2, 4, 1, 2, 1, 2, 100, 1.0}
	}
	mid := ratingSeedPlayer{"Mid", "alpha", 7, 5, 500, 350, 1, 0, 2, 0, 1, 0, 1, 30, 0.2}
	weak := ratingSeedPlayer{"Weak", "bravo", 2, 9, 150, 500, 0, 0, 0, 0, 0, 0, 0, 0, 0.0}
	noRound := ratingSeedPlayer{"NoRound", "alpha", 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0}
	accounts := seedLeaderboardGather(t, st, []leaderboardSeed{
		{strong("Strong1", "alpha"), 1100, true},
		{strong("Strong2", "bravo"), 1300, true},
		{mid, 1500, true},
		{weak, 1200, true},
		{noRound, 1400, false},
	}, 2)
	// Lurker never played a gather and must not be listed.
	if _, err := st.CreateAccount(ctx, "Lurker", "hash", 1_800_000_000); err != nil {
		t.Fatal(err)
	}
	// Mid +2, NoRound +1, Strong1 +1-1, Weak -2, Strong2 0.
	honours := []struct{ voter, target, kind string }{
		{"Strong1", "Mid", "honour"},
		{"Strong2", "Mid", "honour"},
		{"Weak", "NoRound", "honour"},
		{"NoRound", "Strong1", "honour"},
		{"Mid", "Strong1", "dishonour"},
		{"Strong1", "Weak", "dishonour"},
		{"Strong2", "Weak", "dishonour"},
	}
	for i, h := range honours {
		if _, err := st.DB().ExecContext(ctx,
			`INSERT INTO gather_honours (match_id, voter_account_id, target_account_id, kind, created_at) VALUES (1, ?, ?, ?, ?)`,
			accounts[h.voter].ID, accounts[h.target].ID, h.kind, 1_800_001_800+int64(i)); err != nil {
			t.Fatalf("seed honour %d: %v", i, err)
		}
	}

	// Sanity-check the seeded ratings the orderings are built on.
	rated := make(map[string]Stats)
	for _, name := range []string{"Strong1", "Strong2", "Mid", "Weak"} {
		s, err := st.StatsFor(ctx, accounts[name].ID)
		if err != nil {
			t.Fatal(err)
		}
		rated[name] = s
	}
	if rated["Strong1"].Rating.Rounds != 2 || rated["Strong2"].Rating.Rounds != 2 {
		t.Fatalf("strong players should have 2 counted rounds: %+v %+v", rated["Strong1"].Rating, rated["Strong2"].Rating)
	}
	if !ratingScoresTied(rated["Strong1"].Rating.Score, rated["Strong2"].Rating.Score) {
		t.Fatalf("identical stat lines should tie on score: %v vs %v", rated["Strong1"].Rating.Score, rated["Strong2"].Rating.Score)
	}
	if !(rated["Strong1"].Rating.Score > rated["Mid"].Rating.Score && rated["Mid"].Rating.Score > rated["Weak"].Rating.Score) {
		t.Fatalf("seeded scores not ordered: strong=%v mid=%v weak=%v",
			rated["Strong1"].Rating.Score, rated["Mid"].Rating.Score, rated["Weak"].Rating.Score)
	}
	noRoundStats, err := st.StatsFor(ctx, accounts["NoRound"].ID)
	if err != nil {
		t.Fatal(err)
	}
	if noRoundStats.Matches != 1 || noRoundStats.Rating.Rounds != 0 {
		t.Fatalf("NoRound should have one gather and zero counted rounds: %+v", noRoundStats)
	}

	// Default board and GatherLeaderboard keep the MMR order: MMR desc, username asc.
	defaultBoard, err := st.GatherLeaderboard(ctx, 50)
	if err != nil {
		t.Fatal(err)
	}
	wantLeaderboardOrder(t, "default", defaultBoard, "Mid", "NoRound", "Strong2", "Weak", "Strong1")
	for _, tc := range []struct{ label, sortKey string }{
		{"mmr", GatherSortMMR},
		{"unknown sort", "rating"},
		{"empty sort", ""},
		{"mixed case with spaces", " MMR "},
	} {
		board, err := st.GatherLeaderboardBy(ctx, 50, tc.sortKey)
		if err != nil {
			t.Fatal(err)
		}
		wantLeaderboardOrder(t, tc.label, board, "Mid", "NoRound", "Strong2", "Weak", "Strong1")
	}

	// Score: Strong1 and Strong2 tie on score and break by MMR (Strong2 1300 > Strong1
	// 1100); players without a counted round are last even though NoRound has 1400 MMR.
	scoreBoard, err := st.GatherLeaderboardBy(ctx, 50, "score")
	if err != nil {
		t.Fatal(err)
	}
	wantLeaderboardOrder(t, "score", scoreBoard, "Strong2", "Strong1", "Mid", "Weak", "NoRound")
	if scoreBoard[0].Stats.Rating.Rounds == 0 || scoreBoard[1].Stats.Rating.Rounds == 0 {
		t.Errorf("score board should lead with counted-round players: %+v", scoreBoard[:2])
	}
	if last := scoreBoard[len(scoreBoard)-1]; last.Account.Username != "NoRound" || last.Stats.Rating.Rounds != 0 {
		t.Errorf("score board should end with the uncounted player, got %q (rounds %d)", last.Account.Username, last.Stats.Rating.Rounds)
	}
	upperScore, err := st.GatherLeaderboardBy(ctx, 50, "SCORE")
	if err != nil {
		t.Fatal(err)
	}
	wantLeaderboardOrder(t, "uppercase score", upperScore, "Strong2", "Strong1", "Mid", "Weak", "NoRound")

	// Honour: HonourScore desc including negatives (Weak -2 last), then MMR desc.
	honourBoard, err := st.GatherLeaderboardBy(ctx, 50, "honour")
	if err != nil {
		t.Fatal(err)
	}
	wantLeaderboardOrder(t, "honour", honourBoard, "Mid", "NoRound", "Strong2", "Strong1", "Weak")
	wantHonour := map[string]int{"Mid": 2, "NoRound": 1, "Strong2": 0, "Strong1": 0, "Weak": -2}
	for _, e := range honourBoard {
		if want, ok := wantHonour[e.Account.Username]; ok && e.Account.HonourScore != want {
			t.Errorf("honour board %s = %d, want %d", e.Account.Username, e.Account.HonourScore, want)
		}
	}
}

func TestGatherLeaderboardTiesAndDefaultLimit(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	same := func(name, team string) ratingSeedPlayer {
		return ratingSeedPlayer{name, team, 6, 4, 400, 300, 1, 0, 2, 0, 1, 0, 1, 50, 0.5}
	}
	accounts := seedLeaderboardGather(t, st, []leaderboardSeed{
		{same("dave", "alpha"), 1300, true},
		{same("alice", "alpha"), 1200, true},
		{same("Bob", "bravo"), 1200, true},
		{same("Carol", "bravo"), 1200, true},
	}, 1)
	// alice and Carol tie on honour (+1) while Bob and dave stay at 0.
	for i, v := range []struct{ voter, target string }{{"Bob", "alice"}, {"dave", "Carol"}} {
		if _, err := st.DB().ExecContext(ctx,
			`INSERT INTO gather_honours (match_id, voter_account_id, target_account_id, kind, created_at) VALUES (1, ?, ?, 'honour', ?)`,
			accounts[v.voter].ID, accounts[v.target].ID, 1_800_001_800+int64(i)); err != nil {
			t.Fatalf("seed honour %d: %v", i, err)
		}
	}
	daveStats, err := st.StatsFor(ctx, accounts["dave"].ID)
	if err != nil {
		t.Fatal(err)
	}
	aliceStats, err := st.StatsFor(ctx, accounts["alice"].ID)
	if err != nil {
		t.Fatal(err)
	}
	if daveStats.Rating.Rounds != 1 || !ratingScoresTied(daveStats.Rating.Score, aliceStats.Rating.Score) {
		t.Fatalf("identical stats should tie on score: dave=%+v alice=%+v", daveStats.Rating, aliceStats.Rating)
	}

	// All four tie on score, so score order falls through to MMR desc then username asc
	// (case-insensitive): dave (1300), then alice, Bob, Carol (all 1200).
	mmrBoard, err := st.GatherLeaderboardBy(ctx, 50, "mmr")
	if err != nil {
		t.Fatal(err)
	}
	wantLeaderboardOrder(t, "mmr tie", mmrBoard, "dave", "alice", "Bob", "Carol")
	scoreBoard, err := st.GatherLeaderboardBy(ctx, 50, "score")
	if err != nil {
		t.Fatal(err)
	}
	wantLeaderboardOrder(t, "score tie", scoreBoard, "dave", "alice", "Bob", "Carol")

	// alice and Carol tie on honour (+1) and MMR, so username asc puts alice first; the
	// zero-honour pair breaks by MMR (dave 1300 before Bob 1200).
	honourBoard, err := st.GatherLeaderboardBy(ctx, 50, "honour")
	if err != nil {
		t.Fatal(err)
	}
	wantLeaderboardOrder(t, "honour tie", honourBoard, "alice", "Carol", "dave", "Bob")

	two, err := st.GatherLeaderboardBy(ctx, 2, "mmr")
	if err != nil {
		t.Fatal(err)
	}
	wantLeaderboardOrder(t, "limit 2", two, "dave", "alice")
	defaulted, err := st.GatherLeaderboardBy(ctx, 0, "mmr")
	if err != nil {
		t.Fatal(err)
	}
	wantLeaderboardOrder(t, "limit 0 default", defaulted, "dave", "alice", "Bob", "Carol")
	negative, err := st.GatherLeaderboardBy(ctx, -5, "honour")
	if err != nil {
		t.Fatal(err)
	}
	wantLeaderboardOrder(t, "negative limit default", negative, "alice", "Carol", "dave", "Bob")
}

func TestGatherLeaderboardLimitClamp(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	const total = 205
	now := int64(1_800_000_000)
	if _, err := st.DB().ExecContext(ctx,
		`INSERT INTO matches (id, started_at, ended_at, status, maps_played, winner_team) VALUES (1, ?, ?, 'completed', 0, 'alpha')`,
		now, now+1200); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < total; i++ {
		name := fmt.Sprintf("Player%03d", i)
		a, err := st.CreateAccount(ctx, name, "hash", now)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := st.DB().ExecContext(ctx,
			`INSERT INTO match_players (match_id, account_id, username, team, captain, mmr_before) VALUES (1, ?, ?, 'alpha', 0, 1000)`,
			a.ID, name); err != nil {
			t.Fatal(err)
		}
	}
	capped, err := st.GatherLeaderboardBy(ctx, 999, "mmr")
	if err != nil {
		t.Fatal(err)
	}
	if len(capped) != 200 {
		t.Fatalf("limit 999 returned %d rows, want the 200 cap", len(capped))
	}
	if capped[0].Account.Username != "Player000" || capped[len(capped)-1].Account.Username != "Player199" {
		t.Errorf("clamped board spans %s..%s, want Player000..Player199", capped[0].Account.Username, capped[len(capped)-1].Account.Username)
	}
	exact, err := st.GatherLeaderboardBy(ctx, 200, "mmr")
	if err != nil {
		t.Fatal(err)
	}
	if len(exact) != 200 {
		t.Fatalf("limit 200 returned %d rows, want 200", len(exact))
	}
	defaulted, err := st.GatherLeaderboardBy(ctx, 0, "mmr")
	if err != nil {
		t.Fatal(err)
	}
	if len(defaulted) != 50 {
		t.Fatalf("non-positive limit returned %d rows, want the 50 default", len(defaulted))
	}
	if defaulted[0].Account.Username != "Player000" || defaulted[len(defaulted)-1].Account.Username != "Player049" {
		t.Errorf("default board spans %s..%s, want Player000..Player049", defaulted[0].Account.Username, defaulted[len(defaulted)-1].Account.Username)
	}
}
