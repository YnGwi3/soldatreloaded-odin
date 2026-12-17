package store

import (
	"context"
	"database/sql"
	"errors"
)

// SSF3Rating is an account's Street Fighter 3 style 1v1 rating and record. It is separate
// from gather MMR; accounts that never played have no row and read as 1000 / 0 / 0 / 0.
type SSF3Rating struct {
	MMR     int     `json:"mmr"`
	Games   int     `json:"games"`
	Wins    int     `json:"wins"`
	Losses  int     `json:"losses"`
	WinRate float64 `json:"win_rate"`
}

// SSF3Entry is one player on the SSF3 leaderboard: their gather account and their SSF3
// rating record. MMR here is the SSF3 rating, not the account's gather MMR.
type SSF3Entry struct {
	Account Account `json:"account"`
	MMR     int     `json:"mmr"`
	Games   int     `json:"games"`
	Wins    int     `json:"wins"`
	Losses  int     `json:"losses"`
	WinRate float64 `json:"win_rate"`
}

// SSF3For returns an account's SSF3 rating. An account with no rating row reads as 1000
// MMR, zero games and zero win rate; a row with no games played also has zero win rate.
func (s *Store) SSF3For(ctx context.Context, accountID int64) (SSF3Rating, error) {
	rating := SSF3Rating{MMR: 1000}
	err := s.db.QueryRowContext(ctx, `
		SELECT mmr, games, wins, losses FROM ssf3_ratings WHERE account_id = ?`, accountID).Scan(
		&rating.MMR, &rating.Games, &rating.Wins, &rating.Losses)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return SSF3Rating{MMR: 1000}, nil
		}
		return SSF3Rating{}, err
	}
	if rating.Games > 0 {
		rating.WinRate = ratio(rating.Wins, rating.Games)
	}
	return rating, nil
}

// SSF3Leaderboard ranks accounts that have finished at least one SSF3 match by SSF3 MMR,
// then by wins, then case-insensitively by username. Accounts with no rating row or with
// no games played are left out.
func (s *Store) SSF3Leaderboard(ctx context.Context, limit int) ([]SSF3Entry, error) {
	if limit <= 0 || limit > 200 {
		limit = 50
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT `+accountColumns+`,
		       r.mmr, r.games, r.wins, r.losses
		FROM ssf3_ratings r
		JOIN accounts a ON a.id = r.account_id
		`+accountHonourJoin+`
		WHERE r.games > 0
		ORDER BY r.mmr DESC, r.wins DESC, a.username COLLATE NOCASE
		LIMIT ?`, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]SSF3Entry, 0)
	for rows.Next() {
		var e SSF3Entry
		if err := rows.Scan(accountScanTargets(&e.Account, &e.MMR, &e.Games, &e.Wins, &e.Losses)...); err != nil {
			return nil, err
		}
		e.Account.HonourScore = e.Account.Honour - e.Account.Dishonour
		e.WinRate = ratio(e.Wins, e.Games)
		out = append(out, e)
	}
	return out, rows.Err()
}
