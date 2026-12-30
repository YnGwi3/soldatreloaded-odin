package store

import (
	"context"
	"database/sql"
	"errors"
)

// CreateAdminSession stores a website-admin session's token hash. The raw token never
// reaches the database. passwordTag is the SHA-256 of the configured admin password
// hash, so an admin password change invalidates old sessions.
func (s *Store) CreateAdminSession(ctx context.Context, tokenHash, passwordTag []byte, now, expires int64, userAgent string) error {
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO admin_sessions (token_hash, password_tag, created_at, expires_at, user_agent)
		VALUES (?, ?, ?, ?, ?)`, tokenHash, passwordTag, now, expires, userAgent)
	return err
}

// AdminSessionValid reports whether a token hash matches a live admin session for the
// current admin password. An expired session is deleted on the way out.
func (s *Store) AdminSessionValid(ctx context.Context, tokenHash, passwordTag []byte, now int64) (bool, error) {
	var expires int64
	err := s.db.QueryRowContext(ctx, `
		SELECT expires_at FROM admin_sessions
		WHERE token_hash = ? AND password_tag = ?`, tokenHash, passwordTag).Scan(&expires)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	if expires <= now {
		_, _ = s.db.ExecContext(ctx, `DELETE FROM admin_sessions WHERE token_hash = ?`, tokenHash)
		return false, nil
	}
	return true, nil
}

func (s *Store) DeleteAdminSession(ctx context.Context, tokenHash []byte) error {
	_, err := s.db.ExecContext(ctx, `DELETE FROM admin_sessions WHERE token_hash = ?`, tokenHash)
	return err
}

func (s *Store) PurgeExpiredAdminSessions(ctx context.Context, now int64) error {
	_, err := s.db.ExecContext(ctx, `DELETE FROM admin_sessions WHERE expires_at <= ?`, now)
	return err
}
