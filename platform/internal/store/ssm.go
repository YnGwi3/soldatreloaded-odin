package store

import (
	"context"
	"database/sql"
	"errors"
)

// SSMRating is an account's Super Soldat Mates career: a free-for-all TrueSkill rating
// and the same counters the waiting-room deathmatch records (rounds/matches, wins,
// kills, deaths, damage and shots). It is separate from gather and deathmatch MMR;
// accounts that never played read as an empty career.
type SSMRating struct {
	Rounds        int     `json:"rounds"`
	Kills         int     `json:"kills"`
	Deaths        int     `json:"deaths"`
	Wins          int     `json:"wins"`
	DamageDealt   int     `json:"damage_dealt"`
	DamageTaken   int     `json:"damage_taken"`
	Headshots     int     `json:"headshots"`
	ShotsFired    int     `json:"shots_fired"`
	ShotsHit      int     `json:"shots_hit"`
	KDRatio       float64 `json:"kd_ratio"`
	WinRate       float64 `json:"win_rate"`
	DamageRatio   float64 `json:"damage_ratio"`
	Accuracy      float64 `json:"accuracy"`
	HeadshotRatio float64 `json:"headshot_ratio"`
	MMR           int     `json:"mmr"`
}

// SSMEntry is one player on the Super Soldat Mates leaderboard: their gather account and
// their free-for-all career, ranked like the deathmatch ladder.
type SSMEntry struct {
	Account Account `json:"account"`
	Private bool    `json:"private,omitempty"`
	Kills   int     `json:"kills"`
	Deaths  int     `json:"deaths"`
	Rounds  int     `json:"rounds"`
	KDRatio float64 `json:"kd_ratio"`
	Wins    int     `json:"wins"`
	WinRate float64 `json:"win_rate"`
	MMR     int     `json:"mmr"`
}

// SSMFor returns an account's Super Soldat Mates career. An account with no matches
// reads as zeroes in every counter, as does one whose stored row has no finished match.
func (s *Store) SSMFor(ctx context.Context, accountID int64) (SSMRating, error) {
	var st SSMRating
	err := s.db.QueryRowContext(ctx, `
		SELECT games, kills, deaths, wins,
		       damage_dealt, damage_taken, headshots, shots_fired, shots_hit, mmr
		FROM ssm_ratings WHERE account_id = ? AND games > 0`, accountID).Scan(
		&st.Rounds, &st.Kills, &st.Deaths, &st.Wins,
		&st.DamageDealt, &st.DamageTaken, &st.Headshots, &st.ShotsFired, &st.ShotsHit, &st.MMR)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return SSMRating{MMR: 1000}, nil
		}
		return SSMRating{}, err
	}
	st.KDRatio = ratio(st.Kills, st.Deaths)
	st.WinRate = ratio(st.Wins, st.Rounds)
	st.DamageRatio = ratio(st.DamageDealt, st.DamageTaken)
	st.Accuracy = accuracy(st.ShotsHit, st.ShotsFired)
	st.HeadshotRatio = ratio(st.Headshots, st.ShotsHit)
	return st, nil
}

// SSMLeaderboard ranks accounts that have finished at least one Super Soldat Mates
// match: TrueSkill MMR first, then wins, then kills, then fewer deaths, then username —
// the same ordering and columns as the deathmatch ladder. Accounts with no finished
// match are left out.
func (s *Store) SSMLeaderboard(ctx context.Context, limit int) ([]SSMEntry, error) {
	if limit <= 0 || limit > 200 {
		limit = 50
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT `+accountColumns+`,
		       r.kills, r.deaths, r.games, r.wins, r.mmr
		FROM ssm_ratings r
		JOIN accounts a ON a.id = r.account_id
		`+accountHonourJoin+`
		WHERE r.games > 0
		ORDER BY r.mmr DESC, r.wins DESC, r.kills DESC, r.deaths ASC, a.username COLLATE NOCASE
		LIMIT ?`, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]SSMEntry, 0)
	for rows.Next() {
		var e SSMEntry
		if err := rows.Scan(accountScanTargets(&e.Account, &e.Kills, &e.Deaths, &e.Rounds, &e.Wins, &e.MMR)...); err != nil {
			return nil, err
		}
		e.Account.HonourScore = e.Account.Honour - e.Account.Dishonour
		e.KDRatio = ratio(e.Kills, e.Deaths)
		e.WinRate = ratio(e.Wins, e.Rounds)
		out = append(out, e)
	}
	return out, rows.Err()
}
