// Package store is the platform's access to the shared SQLite database. The Odin
// gather server opens the same file with the raw C API, so the schema and the column
// names here are the contract between the two programs.
package store

import (
	"context"
	"database/sql"
	_ "embed"
	"fmt"
	"time"

	_ "modernc.org/sqlite"
)

//go:embed schema.sql
var schema string

type Store struct {
	db *sql.DB
}

// Open opens path, waits for writers, switches it to WAL and makes sure every table is
// there. It is safe to call from the website and the game server at the same time.
func Open(path string) (*Store, error) {
	dsn := "file:" + path + "?_pragma=busy_timeout(5000)&_pragma=journal_mode(WAL)&_pragma=foreign_keys(ON)"
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(4)
	db.SetMaxIdleConns(4)
	db.SetConnMaxLifetime(time.Hour)
	if _, err := db.Exec(schema); err != nil {
		db.Close()
		return nil, fmt.Errorf("create schema: %w", err)
	}
	return &Store{db: db}, nil
}

func (s *Store) Close() error { return s.db.Close() }

func (s *Store) DB() *sql.DB { return s.db }

// Account is a player's login and rating. Username is unique case-insensitively.
type Account struct {
	ID         int64  `json:"id"`
	Username   string `json:"username"`
	MMR        int    `json:"mmr"`
	MMRGames   int    `json:"mmr_games"`
	CreatedAt  int64  `json:"created_at"`
	LastSeenAt int64  `json:"last_seen_at"`
}

func scanAccount(row interface{ Scan(...any) error }) (Account, error) {
	var a Account
	err := row.Scan(&a.ID, &a.Username, &a.MMR, &a.MMRGames, &a.CreatedAt, &a.LastSeenAt)
	return a, err
}

func (s *Store) AccountByID(ctx context.Context, id int64) (Account, error) {
	return scanAccount(s.db.QueryRowContext(ctx, `
		SELECT id, username, mmr, mmr_games, created_at, last_seen_at
		FROM accounts WHERE id = ?`, id))
}

func (s *Store) AccountByUsername(ctx context.Context, username string) (Account, error) {
	return scanAccount(s.db.QueryRowContext(ctx, `
		SELECT id, username, mmr, mmr_games, created_at, last_seen_at
		FROM accounts WHERE username = ? COLLATE NOCASE`, username))
}

// CreateAccount returns ErrUsernameTaken when the name is already held.
func (s *Store) CreateAccount(ctx context.Context, username, passwordHash string, now int64) (Account, error) {
	res, err := s.db.ExecContext(ctx, `
		INSERT INTO accounts (username, password_hash, created_at, last_seen_at)
		VALUES (?, ?, ?, ?)`, username, passwordHash, now, now)
	if err != nil {
		if isUniqueErr(err) {
			return Account{}, ErrUsernameTaken
		}
		return Account{}, err
	}
	id, err := res.LastInsertId()
	if err != nil {
		return Account{}, err
	}
	return s.AccountByID(ctx, id)
}

func (s *Store) PasswordHash(ctx context.Context, username string) (accountID int64, hash string, err error) {
	err = s.db.QueryRowContext(ctx, `
		SELECT id, password_hash FROM accounts WHERE username = ? COLLATE NOCASE`, username).Scan(&accountID, &hash)
	return
}

func (s *Store) TouchAccount(ctx context.Context, id int64, now int64) error {
	_, err := s.db.ExecContext(ctx, `UPDATE accounts SET last_seen_at = ? WHERE id = ?`, now, id)
	return err
}

func (s *Store) Leaderboard(ctx context.Context, limit int) ([]Account, error) {
	if limit <= 0 || limit > 200 {
		limit = 50
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT id, username, mmr, mmr_games, created_at, last_seen_at
		FROM accounts
		ORDER BY mmr DESC, mmr_games DESC, username COLLATE NOCASE
		LIMIT ?`, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Account
	for rows.Next() {
		a, err := scanAccount(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, a)
	}
	return out, rows.Err()
}
