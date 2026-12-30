package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"math"
	"testing"
)

func TestTrueSkillEqualTeamsAlphaWin(t *testing.T) {
	alpha := []trueSkillRating{
		{Mu: trueSkillMu, Sigma: trueSkillSigma},
		{Mu: trueSkillMu, Sigma: trueSkillSigma},
		{Mu: trueSkillMu, Sigma: trueSkillSigma},
	}
	bravo := append([]trueSkillRating(nil), alpha...)
	if !trueSkillUpdate(alpha, bravo, trueSkillAlpha) {
		t.Fatal("equal 3v3 update failed")
	}
	const (
		wantAlphaMu = 27.676595194489245
		wantBravoMu = 22.323404805510755
		wantSigma   = 7.956805233846696
	)
	for i := range alpha {
		if math.Abs(alpha[i].Mu-wantAlphaMu) > 1e-12 || math.Abs(alpha[i].Sigma-wantSigma) > 1e-12 {
			t.Errorf("alpha[%d] = %+v, want mu %v sigma %v", i, alpha[i], wantAlphaMu, wantSigma)
		}
		if math.Abs(bravo[i].Mu-wantBravoMu) > 1e-12 || math.Abs(bravo[i].Sigma-wantSigma) > 1e-12 {
			t.Errorf("bravo[%d] = %+v, want mu %v sigma %v", i, bravo[i], wantBravoMu, wantSigma)
		}
	}
	if got := trueSkillDisplayMMR(alpha[0].Mu); got != 1021 {
		t.Errorf("alpha MMR = %d, want 1021", got)
	}
	if got := trueSkillDisplayMMR(bravo[0].Mu); got != 979 {
		t.Errorf("bravo MMR = %d, want 979", got)
	}
}

type ratingFixture struct {
	matches []gatherRatingMatch
	anchors map[int64]trueSkillRating
	final   map[int64]trueSkillRating
	counts  map[int64]int
}

// seedRatingHistory creates eight accounts. Match 1 is a legacy Elo-era match (±16).
// Matches 2-4 are TrueSkill: match 2 is the TrueSkill epoch and matches 3-4 include new
// accounts and accounts that never appeared after match 2.
func seedGatherRatingHistory(t *testing.T, st *Store) ratingFixture {
	t.Helper()
	ctx := context.Background()
	exec := func(query string, args ...any) {
		t.Helper()
		if _, err := st.DB().ExecContext(ctx, query, args...); err != nil {
			t.Fatalf("seed rating history: %v", err)
		}
	}
	for id := 1; id <= 8; id++ {
		exec(`INSERT INTO accounts (id, username, password_hash, created_at) VALUES (?, ?, 'x', 1)`, id, fmt.Sprintf("P%d", id))
	}

	var matches []gatherRatingMatch
	legacy := gatherRatingMatch{ID: 1, EndedAt: 200, Winner: "bravo"}
	exec(`INSERT INTO matches (id, started_at, ended_at, status, winner_team) VALUES (1, 100, 200, 'completed', 'bravo')`)
	for id := 1; id <= 6; id++ {
		team, after := "alpha", 984
		if id >= 4 {
			team, after = "bravo", 1016
		}
		legacy.Players = append(legacy.Players, gatherRatingPlayer{
			AccountID: int64(id), Team: team, MMRBefore: 1000, MMRAfter: sqlInt64(after),
		})
		exec(`INSERT INTO match_players (match_id, account_id, username, team, mmr_before, mmr_after)
			VALUES (1, ?, ?, ?, 1000, ?)`, id, fmt.Sprintf("P%d", id), team, after)
	}
	matches = append(matches, legacy)

	anchors := make(map[int64]trueSkillRating)
	ratings := make(map[int64]trueSkillRating)
	for id := 1; id <= 6; id++ {
		mmr := 984
		if id >= 4 {
			mmr = 1016
		}
		r := trueSkillRating{Mu: trueSkillMuFromMMR(mmr), Sigma: trueSkillSigma}
		anchors[int64(id)] = r
		ratings[int64(id)] = r
	}
	for id := int64(7); id <= 8; id++ {
		r := trueSkillRating{Mu: trueSkillMu, Sigma: trueSkillSigma}
		anchors[id] = r
		ratings[id] = r
	}

	trueSkillMatches := []struct {
		id      int64
		winner  string
		alpha   []int64
		bravo   []int64
		endedAt int64
	}{
		{2, "alpha", []int64{1, 2, 3}, []int64{4, 5, 6}, 300},
		{3, "bravo", []int64{1, 2, 7}, []int64{3, 5, 8}, 400},
		{4, "alpha", []int64{1, 7, 5}, []int64{2, 8, 3}, 500},
	}
	for _, tm := range trueSkillMatches {
		m := gatherRatingMatch{ID: tm.id, EndedAt: tm.endedAt, Winner: tm.winner}
		for _, id := range tm.alpha {
			m.Players = append(m.Players, gatherRatingPlayer{AccountID: id, Team: "alpha"})
		}
		for _, id := range tm.bravo {
			m.Players = append(m.Players, gatherRatingPlayer{AccountID: id, Team: "bravo"})
		}
		before, after, ok := trueSkillMatchStep(ratings, m)
		if !ok {
			t.Fatalf("TrueSkill seed match %d failed", tm.id)
		}
		exec(`INSERT INTO matches (id, started_at, ended_at, status, winner_team) VALUES (?, ?, ?, 'completed', ?)`,
			tm.id, tm.endedAt-100, tm.endedAt, tm.winner)
		for i := range m.Players {
			p := &m.Players[i]
			p.MMRBefore = before[p.AccountID]
			p.MMRAfter = sqlInt64(after[p.AccountID])
			exec(`INSERT INTO match_players (match_id, account_id, username, team, mmr_before, mmr_after)
				VALUES (?, ?, ?, ?, ?, ?)`, tm.id, p.AccountID, fmt.Sprintf("P%d", p.AccountID), p.Team, p.MMRBefore, after[p.AccountID])
		}
		matches = append(matches, m)
	}

	counts := make(map[int64]int)
	for _, m := range matches {
		for _, p := range m.Players {
			counts[p.AccountID]++
		}
	}
	for id, r := range ratings {
		exec(`UPDATE accounts SET mmr = ?, mmr_mu = ?, mmr_sigma = ?, mmr_games = ? WHERE id = ?`,
			trueSkillDisplayMMR(r.Mu), r.Mu, r.Sigma, counts[id], id)
	}
	return ratingFixture{matches: matches, anchors: anchors, final: ratings, counts: counts}
}

func sqlInt64(v int) sql.NullInt64 { return sql.NullInt64{Int64: int64(v), Valid: true} }

// replayExpected replays TrueSkill-era matches from anchors, skipping skipID and
// counting every remaining completed match (legacy included) for mmr_games.
func replayExpected(anchors map[int64]trueSkillRating, matches []gatherRatingMatch, skipID int64) (
	ratings map[int64]trueSkillRating,
	counts map[int64]int,
	matchMMR map[int64]map[int64]struct{ before, after int },
) {
	ratings = make(map[int64]trueSkillRating, len(anchors))
	for id, r := range anchors {
		ratings[id] = r
	}
	counts = make(map[int64]int)
	matchMMR = make(map[int64]map[int64]struct{ before, after int })
	for i, m := range matches {
		if m.ID == skipID {
			continue
		}
		for _, p := range m.Players {
			counts[p.AccountID]++
		}
		if i == 0 { // legacy Elo match
			continue
		}
		before, after, ok := trueSkillMatchStep(ratings, m)
		if !ok {
			panic("replayExpected: trueSkillMatchStep failed")
		}
		mm := make(map[int64]struct{ before, after int })
		for _, p := range m.Players {
			mm[p.AccountID] = struct{ before, after int }{before[p.AccountID], after[p.AccountID]}
		}
		matchMMR[m.ID] = mm
	}
	return
}

func TestDetectTrueSkillEpoch(t *testing.T) {
	st := openTest(t)
	fx := seedGatherRatingHistory(t, st)
	ctx := context.Background()
	matches, err := loadCompletedGathers(ctx, st.DB())
	if err != nil {
		t.Fatal(err)
	}
	accounts, err := loadGatherRatingAccounts(ctx, st.DB())
	if err != nil {
		t.Fatal(err)
	}
	epoch, anchors, err := detectTrueSkillEpoch(matches, accounts)
	if err != nil {
		t.Fatal(err)
	}
	if epoch != 1 || matches[epoch].ID != 2 {
		t.Fatalf("TrueSkill epoch = match %d, want match 2", matches[epoch].ID)
	}
	if len(anchors) != 8 {
		t.Errorf("anchors = %d, want 8 accounts", len(anchors))
	}
	for id, want := range fx.anchors {
		if got := anchors[id]; math.Abs(got.Mu-want.Mu) > 1e-12 || math.Abs(got.Sigma-want.Sigma) > 1e-12 {
			t.Errorf("anchor %d = %+v, want %+v", id, got, want)
		}
	}
}

func TestDeleteGatherRebuildsLatestRatings(t *testing.T) {
	st := openTest(t)
	fx := seedGatherRatingHistory(t, st)
	ctx := context.Background()
	if err := st.DeleteGather(ctx, 4); err != nil {
		t.Fatalf("delete latest gather: %v", err)
	}
	ratings, counts, _ := replayExpected(fx.anchors, fx.matches, 4)
	checkAccounts(t, st, ratings, counts)

	// The history is still self-consistent for a later deletion.
	checkReplayable(t, st, 2)
}

func TestDeleteGatherRebuildsMiddleRatings(t *testing.T) {
	st := openTest(t)
	fx := seedGatherRatingHistory(t, st)
	ctx := context.Background()
	if err := st.DeleteGather(ctx, 3); err != nil {
		t.Fatalf("delete middle gather: %v", err)
	}
	ratings, counts, matchMMR := replayExpected(fx.anchors, fx.matches, 3)
	checkAccounts(t, st, ratings, counts)
	// Match 4 follows the deleted gather and its stored MMRs must change.
	checkMatchMMR(t, st, 4, matchMMR[4])
	checkMatchMMR(t, st, 2, matchMMR[2])
	checkReplayable(t, st, 2)
}

func TestDeleteEpochGatherAndLegacyGuard(t *testing.T) {
	st := openTest(t)
	fx := seedGatherRatingHistory(t, st)
	ctx := context.Background()

	// The legacy Elo-era gather is refused and changes nothing.
	if err := st.DeleteGather(ctx, 1); !errors.Is(err, ErrGatherLegacy) {
		t.Fatalf("delete legacy gather: %v, want ErrGatherLegacy", err)
	}
	if got := scalarCount(t, st, `SELECT COUNT(*) FROM matches WHERE id = 1`); got != 1 {
		t.Fatalf("legacy match after refused delete = %d, want 1", got)
	}

	// Deleting the first TrueSkill gather leaves the later matches replayable. Accounts
	// that only appeared in the deleted gather return to their pre-TrueSkill anchors.
	if err := st.DeleteGather(ctx, 2); err != nil {
		t.Fatalf("delete epoch gather: %v", err)
	}
	ratings, counts, matchMMR := replayExpected(fx.anchors, fx.matches, 2)
	checkAccounts(t, st, ratings, counts)
	checkMatchMMR(t, st, 3, matchMMR[3])
	checkMatchMMR(t, st, 4, matchMMR[4])
	checkReplayable(t, st, 3)
}

func TestDeleteGatherRefusesWhileLive(t *testing.T) {
	st := openTest(t)
	fx := seedGatherRatingHistory(t, st)
	ctx := context.Background()
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO matches (id, started_at, status) VALUES (99, 1000, 'live')`); err != nil {
		t.Fatal(err)
	}
	beforeRatings, beforeCounts, _ := replayExpected(fx.anchors, fx.matches, -1)
	if err := st.DeleteGather(ctx, 4); !errors.Is(err, ErrGatherActive) {
		t.Fatalf("delete completed gather with a live gather: %v, want ErrGatherActive", err)
	}
	if got := scalarCount(t, st, `SELECT COUNT(*) FROM matches WHERE id = 4`); got != 1 {
		t.Fatalf("gather was deleted despite live guard: %d", got)
	}
	checkAccounts(t, st, beforeRatings, beforeCounts)
}

func checkAccounts(t *testing.T, st *Store, ratings map[int64]trueSkillRating, counts map[int64]int) {
	t.Helper()
	for id, want := range ratings {
		var mmr, games int
		var mu, sigma float64
		if err := st.DB().QueryRow(`SELECT mmr, mmr_mu, mmr_sigma, mmr_games FROM accounts WHERE id = ?`, id).
			Scan(&mmr, &mu, &sigma, &games); err != nil {
			t.Fatal(err)
		}
		if mmr != trueSkillDisplayMMR(want.Mu) || games != counts[id] ||
			math.Abs(mu-want.Mu) > 1e-12 || math.Abs(sigma-want.Sigma) > 1e-12 {
			t.Errorf("account %d = mmr %d mu %.12f sigma %.12f games %d, want mmr %d mu %.12f sigma %.12f games %d",
				id, mmr, mu, sigma, games, trueSkillDisplayMMR(want.Mu), want.Mu, want.Sigma, counts[id])
		}
	}
}

func checkMatchMMR(t *testing.T, st *Store, matchID int64, want map[int64]struct{ before, after int }) {
	t.Helper()
	for id, mm := range want {
		var before, after int
		if err := st.DB().QueryRow(`SELECT mmr_before, mmr_after FROM match_players WHERE match_id = ? AND account_id = ?`, matchID, id).
			Scan(&before, &after); err != nil {
			t.Fatal(err)
		}
		if before != mm.before || after != mm.after {
			t.Errorf("match %d account %d MMR = %d/%d, want %d/%d", matchID, id, before, after, mm.before, mm.after)
		}
	}
}

// checkReplayable asserts that the surviving history can be detected again. A deletion
// of the epoch gather would otherwise lose the pre-TrueSkill anchors for later rebuilds.
func checkReplayable(t *testing.T, st *Store, wantEpoch int64) {
	t.Helper()
	ctx := context.Background()
	matches, err := loadCompletedGathers(ctx, st.DB())
	if err != nil {
		t.Fatal(err)
	}
	accounts, err := loadGatherRatingAccounts(ctx, st.DB())
	if err != nil {
		t.Fatal(err)
	}
	epoch, _, err := detectTrueSkillEpoch(matches, accounts)
	if err != nil {
		t.Fatalf("history not replayable after deletion: %v", err)
	}
	if epoch >= len(matches) || matches[epoch].ID != wantEpoch {
		t.Fatalf("detected epoch = match %d, want match %d", matches[epoch].ID, wantEpoch)
	}
}

func scalarCount(t *testing.T, st *Store, query string, args ...any) int {
	t.Helper()
	var n int
	if err := st.DB().QueryRow(query, args...).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}
