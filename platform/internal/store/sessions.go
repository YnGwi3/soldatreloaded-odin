package store

import (
	"context"
	"database/sql"
	"errors"
)

// CreateSession stores the SHA-256 of a login token. The raw token never reaches the
// database; the client keeps it, and the game server hashes what the client sends.
func (s *Store) CreateSession(ctx context.Context, accountID int64, tokenHash []byte, now, expires int64, userAgent string) error {
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO sessions (token_hash, account_id, created_at, expires_at, user_agent)
		VALUES (?, ?, ?, ?, ?)`, tokenHash, accountID, now, expires, userAgent)
	return err
}

// SessionAccount returns the account a token hash belongs to, and ErrSessionGone for
// one that expired (which is deleted on the way out).
func (s *Store) SessionAccount(ctx context.Context, tokenHash []byte, now int64) (Account, error) {
	row := s.db.QueryRowContext(ctx, `
		SELECT a.id, a.username, a.mmr, a.mmr_games, a.created_at, a.last_seen_at, s.expires_at
		FROM sessions s JOIN accounts a ON a.id = s.account_id
		WHERE s.token_hash = ?`, tokenHash)
	var (
		a       Account
		expires int64
	)
	if err := row.Scan(&a.ID, &a.Username, &a.MMR, &a.MMRGames, &a.CreatedAt, &a.LastSeenAt, &expires); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return Account{}, ErrSessionGone
		}
		return Account{}, err
	}
	if expires <= now {
		_, _ = s.db.ExecContext(ctx, `DELETE FROM sessions WHERE token_hash = ?`, tokenHash)
		return Account{}, ErrSessionGone
	}
	return a, nil
}

func (s *Store) DeleteSession(ctx context.Context, tokenHash []byte) error {
	_, err := s.db.ExecContext(ctx, `DELETE FROM sessions WHERE token_hash = ?`, tokenHash)
	return err
}

func (s *Store) PurgeExpiredSessions(ctx context.Context, now int64) error {
	_, err := s.db.ExecContext(ctx, `DELETE FROM sessions WHERE expires_at <= ?`, now)
	return err
}
