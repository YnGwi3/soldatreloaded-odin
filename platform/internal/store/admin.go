package store

import (
	"context"
	"database/sql"
	"errors"
	"strings"
)

// AdminGather is one match row as the admin panel lists it. PlayersText is the
// comma-separated roster stored with the match, for quick identification.
type AdminGather struct {
	ID          int64
	StartedAt   int64
	EndedAt     int64
	Status      string
	Winner      string
	AlphaWins   int
	BravoWins   int
	DrawnMaps   int
	MapsPlayed  int
	PlayersText string
}

// AdminGathers returns the most recent match rows, live and completed alike.
func (s *Store) AdminGathers(ctx context.Context, limit int) ([]AdminGather, error) {
	if limit <= 0 || limit > 500 {
		limit = 100
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT m.id, m.started_at, COALESCE(m.ended_at, 0), m.status, COALESCE(m.winner_team, ''),
		       m.alpha_wins, m.bravo_wins, m.drawn_maps, m.maps_played,
		       COALESCE((SELECT GROUP_CONCAT(username, ', ')
		                 FROM match_players mp WHERE mp.match_id = m.id), '')
		FROM matches m
		ORDER BY m.id DESC
		LIMIT ?`, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]AdminGather, 0)
	for rows.Next() {
		var g AdminGather
		if err := rows.Scan(&g.ID, &g.StartedAt, &g.EndedAt, &g.Status, &g.Winner,
			&g.AlphaWins, &g.BravoWins, &g.DrawnMaps, &g.MapsPlayed, &g.PlayersText); err != nil {
			return nil, err
		}
		out = append(out, g)
	}
	return out, rows.Err()
}

// DeleteGather removes a completed (or aborted) gather and, through the foreign-key
// cascades, its roster, maps, player stats, weapon stats, heatmap events and honours.
// For a completed gather it rebuilds the surviving TrueSkill-era history from the
// detected TrueSkill epoch: every surviving gather's MMR before/after and each affected
// account's MMR, uncertainty and rated-game count are recalculated in the same
// transaction. Pre-TrueSkill Elo-era gathers are refused because there is no TrueSkill
// baseline to rebuild from, and a live gather blocks completed-gather deletion so a
// running server cannot write ratings from stale in-memory values. Live targets are
// always refused; an aborted target has no ratings to rebuild.
func (s *Store) DeleteGather(ctx context.Context, id int64) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()

	// Acquire the write lock before the rating history is read, so a gather completing
	// on another server cannot interleave a ratings update with the rebuild.
	if _, err := tx.ExecContext(ctx, `UPDATE matches SET status = status WHERE id = ?`, id); err != nil {
		return err
	}
	var status string
	if err := tx.QueryRowContext(ctx, `SELECT status FROM matches WHERE id = ?`, id).Scan(&status); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return ErrNotFound
		}
		return err
	}
	if status == "live" {
		return ErrGatherLive
	}
	if status == "aborted" {
		if _, err := tx.ExecContext(ctx, `DELETE FROM matches WHERE id = ?`, id); err != nil {
			return err
		}
		return tx.Commit()
	}

	var live int
	if err := tx.QueryRowContext(ctx, `SELECT COUNT(*) FROM matches WHERE status = 'live'`).Scan(&live); err != nil {
		return err
	}
	if live > 0 {
		return ErrGatherActive
	}
	matches, err := loadCompletedGathers(ctx, tx)
	if err != nil {
		return err
	}
	accounts, err := loadGatherRatingAccounts(ctx, tx)
	if err != nil {
		return err
	}
	epoch, anchors, err := detectTrueSkillEpoch(matches, accounts)
	if err != nil {
		return err
	}
	targetIndex := -1
	for i := range matches {
		if matches[i].ID == id {
			targetIndex = i
			break
		}
	}
	if targetIndex < 0 {
		return ErrNotFound
	}
	if targetIndex < epoch {
		return ErrGatherLegacy
	}
	if err := deleteGatherAndRebuildRatings(ctx, tx, matches, epoch, anchors, id); err != nil {
		return err
	}
	return tx.Commit()
}

// AdminAccounts returns accounts matching query (username substring or exact numeric
// id), newest first, plus the full match count. A blank query lists every account.
func (s *Store) AdminAccounts(ctx context.Context, query string, limit int) ([]Account, int, error) {
	if limit <= 0 || limit > 500 {
		limit = 200
	}
	query = strings.TrimSpace(query)
	const where = `WHERE (? = '' OR instr(lower(a.username), lower(?)) > 0 OR CAST(a.id AS TEXT) = ?)`
	var total int
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM accounts a `+where, query, query, query).Scan(&total); err != nil {
		return nil, 0, err
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT `+accountColumns+`
		FROM accounts a
		`+accountHonourJoin+`
		`+where+`
		ORDER BY a.id DESC
		LIMIT ?`, query, query, query, limit)
	if err != nil {
		return nil, 0, err
	}
	defer rows.Close()
	out := make([]Account, 0)
	for rows.Next() {
		a, err := scanAccount(rows)
		if err != nil {
			return nil, 0, err
		}
		out = append(out, a)
	}
	return out, total, rows.Err()
}

// SetAccountBan bans an account from playing (bannedAt > 0) or lifts the ban (bannedAt
// 0). A ban does not sign the account out of the website: the same login is used by the
// client, and the game servers refuse the account on their own. It changes no match data.
func (s *Store) SetAccountBan(ctx context.Context, id int64, banned bool, reason string, now int64) error {
	var bannedAt int64
	if banned {
		bannedAt = now
		if strings.TrimSpace(reason) == "" {
			reason = "Banned by an admin"
		}
	} else {
		reason = ""
	}
	res, err := s.db.ExecContext(ctx, `UPDATE accounts SET banned_at = ?, ban_reason = ? WHERE id = ?`, bannedAt, reason, id)
	if err != nil {
		return err
	}
	n, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if n == 0 {
		return ErrNotFound
	}
	return nil
}
