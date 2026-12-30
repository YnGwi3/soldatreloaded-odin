package store

import (
	"context"
	"database/sql"
	"math"
)

// trueSkillEpochTolerance is the floating-point slack when checking a rebuilt rating
// against the account's stored TrueSkill mean and uncertainty. The real values agree to
// far better than this; the tolerance only absorbs libm differences.
const trueSkillEpochTolerance = 1e-6

type gatherRatingAccount struct {
	MMR   int
	Mu    float64
	Sigma float64
}

type gatherRatingPlayer struct {
	AccountID int64
	Team      string
	MMRBefore int
	MMRAfter  sql.NullInt64
}

type gatherRatingMatch struct {
	ID      int64
	EndedAt int64
	Winner  string
	Players []gatherRatingPlayer
}

type gatherRatingQueryer interface {
	QueryContext(context.Context, string, ...any) (*sql.Rows, error)
	QueryRowContext(context.Context, string, ...any) *sql.Row
}

type gatherRatingExecer interface {
	gatherRatingQueryer
	ExecContext(context.Context, string, ...any) (sql.Result, error)
}

// loadCompletedGathers reads the completed gather history in the order the game servers
// rated it: completion time, then match id.
func loadCompletedGathers(ctx context.Context, q gatherRatingQueryer) ([]gatherRatingMatch, error) {
	rows, err := q.QueryContext(ctx, `
		SELECT id, COALESCE(ended_at, 0), COALESCE(winner_team, '')
		FROM matches
		WHERE status = 'completed'
		ORDER BY ended_at, id`)
	if err != nil {
		return nil, err
	}
	var out []gatherRatingMatch
	for rows.Next() {
		var m gatherRatingMatch
		if err := rows.Scan(&m.ID, &m.EndedAt, &m.Winner); err != nil {
			rows.Close()
			return nil, err
		}
		out = append(out, m)
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return nil, err
	}
	rows.Close()

	for i := range out {
		m := &out[i]
		prows, err := q.QueryContext(ctx, `
			SELECT account_id, team, mmr_before, mmr_after
			FROM match_players WHERE match_id = ? ORDER BY account_id`, m.ID)
		if err != nil {
			return nil, err
		}
		for prows.Next() {
			var p gatherRatingPlayer
			if err := prows.Scan(&p.AccountID, &p.Team, &p.MMRBefore, &p.MMRAfter); err != nil {
				prows.Close()
				return nil, err
			}
			m.Players = append(m.Players, p)
		}
		if err := prows.Err(); err != nil {
			prows.Close()
			return nil, err
		}
		prows.Close()
	}
	return out, nil
}

func loadGatherRatingAccounts(ctx context.Context, q gatherRatingQueryer) (map[int64]gatherRatingAccount, error) {
	rows, err := q.QueryContext(ctx, `SELECT id, mmr, mmr_mu, mmr_sigma FROM accounts`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make(map[int64]gatherRatingAccount)
	for rows.Next() {
		var id int64
		var a gatherRatingAccount
		if err := rows.Scan(&id, &a.MMR, &a.Mu, &a.Sigma); err != nil {
			return nil, err
		}
		out[id] = a
	}
	return out, rows.Err()
}

func trueSkillOutcomeFor(winner string) trueSkillOutcome {
	switch winner {
	case "alpha":
		return trueSkillAlpha
	case "bravo":
		return trueSkillBravo
	default:
		return trueSkillDraw
	}
}

// trueSkillMatchStep applies one completed match to ratings, in place. The before and
// after displayed MMRs are returned for checking or for rewriting a surviving history.
func trueSkillMatchStep(ratings map[int64]trueSkillRating, m gatherRatingMatch) (before, after map[int64]int, ok bool) {
	before = make(map[int64]int, len(m.Players))
	after = make(map[int64]int, len(m.Players))
	alphaIDs := make([]int64, 0, len(m.Players))
	bravoIDs := make([]int64, 0, len(m.Players))
	alpha := make([]trueSkillRating, 0, len(m.Players))
	bravo := make([]trueSkillRating, 0, len(m.Players))
	for _, p := range m.Players {
		r, found := ratings[p.AccountID]
		if !found {
			return nil, nil, false
		}
		before[p.AccountID] = trueSkillDisplayMMR(r.Mu)
		switch p.Team {
		case "alpha":
			alphaIDs = append(alphaIDs, p.AccountID)
			alpha = append(alpha, r)
		case "bravo":
			bravoIDs = append(bravoIDs, p.AccountID)
			bravo = append(bravo, r)
		default:
			return nil, nil, false
		}
	}
	if len(alpha) == 0 || len(bravo) == 0 || !trueSkillUpdate(alpha, bravo, trueSkillOutcomeFor(m.Winner)) {
		return nil, nil, false
	}
	for i, id := range alphaIDs {
		ratings[id] = alpha[i]
		after[id] = trueSkillDisplayMMR(alpha[i].Mu)
	}
	for i, id := range bravoIDs {
		ratings[id] = bravo[i]
		after[id] = trueSkillDisplayMMR(bravo[i].Mu)
	}
	return before, after, true
}

// detectTrueSkillEpoch finds the earliest completed gather whose history, replayed with
// the current TrueSkill update, exactly reproduces every later per-match MMR and each
// account's current rating. That gather is the TrueSkill epoch; earlier completed gathers
// were rated by the old Elo code. It also returns the pre-epoch anchor rating of every
// account that appeared in the TrueSkill era.
func detectTrueSkillEpoch(matches []gatherRatingMatch, accounts map[int64]gatherRatingAccount) (int, map[int64]trueSkillRating, error) {
	for start := 0; start < len(matches); start++ {
		ratings := make(map[int64]trueSkillRating)
		anchors := make(map[int64]trueSkillRating)
		ok := true
		for _, m := range matches[start:] {
			for _, p := range m.Players {
				r, seen := ratings[p.AccountID]
				if !seen {
					r = trueSkillRating{Mu: trueSkillMuFromMMR(p.MMRBefore), Sigma: trueSkillSigma}
					ratings[p.AccountID] = r
					anchors[p.AccountID] = r
				}
				if trueSkillDisplayMMR(r.Mu) != p.MMRBefore {
					ok = false
					break
				}
			}
			if !ok {
				break
			}
			_, after, good := trueSkillMatchStep(ratings, m)
			if !good {
				ok = false
				break
			}
			for _, p := range m.Players {
				if !p.MMRAfter.Valid || after[p.AccountID] != int(p.MMRAfter.Int64) {
					ok = false
					break
				}
			}
			if !ok {
				break
			}
		}
		if !ok {
			continue
		}
		for id, r := range ratings {
			cur, found := accounts[id]
			if !found || trueSkillDisplayMMR(r.Mu) != cur.MMR ||
				math.Abs(r.Mu-cur.Mu) > trueSkillEpochTolerance ||
				math.Abs(r.Sigma-cur.Sigma) > trueSkillEpochTolerance {
				ok = false
				break
			}
		}
		if ok {
			return start, anchors, nil
		}
	}
	return 0, nil, ErrRatingHistory
}

// deleteGatherAndRebuildRatings removes a completed gather, rebuilds every surviving
// TrueSkill match in place from the epoch anchors, and updates the affected accounts.
// The caller holds the write transaction and has already established that the target is
// a completed gather at or after the TrueSkill epoch.
func deleteGatherAndRebuildRatings(ctx context.Context, tx gatherRatingExecer, matches []gatherRatingMatch, epoch int, anchors map[int64]trueSkillRating, targetID int64) error {
	if _, err := tx.ExecContext(ctx, `DELETE FROM matches WHERE id = ?`, targetID); err != nil {
		return err
	}

	remaining := make([]gatherRatingMatch, 0, len(matches)-1)
	counts := make(map[int64]int)
	for i, m := range matches {
		if m.ID == targetID || i < epoch {
			continue
		}
		remaining = append(remaining, m)
	}
	for _, m := range matches {
		if m.ID == targetID {
			continue
		}
		for _, p := range m.Players {
			counts[p.AccountID]++
		}
	}

	ratings := make(map[int64]trueSkillRating, len(anchors))
	for id, r := range anchors {
		ratings[id] = r
	}
	for _, m := range remaining {
		before, after, ok := trueSkillMatchStep(ratings, m)
		if !ok {
			return ErrRatingHistory
		}
		for _, p := range m.Players {
			if _, err := tx.ExecContext(ctx, `
				UPDATE match_players SET mmr_before = ?, mmr_after = ?
				WHERE match_id = ? AND account_id = ?`,
				before[p.AccountID], after[p.AccountID], m.ID, p.AccountID); err != nil {
				return err
			}
		}
	}
	for id := range anchors {
		r, found := ratings[id]
		if !found {
			return ErrRatingHistory
		}
		if _, err := tx.ExecContext(ctx, `
			UPDATE accounts SET mmr = ?, mmr_mu = ?, mmr_sigma = ?, mmr_games = ?
			WHERE id = ?`,
			trueSkillDisplayMMR(r.Mu), r.Mu, r.Sigma, counts[id], id); err != nil {
			return err
		}
	}
	return nil
}
