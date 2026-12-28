package store

import (
	"context"
	"database/sql"
	"errors"
)

// Community news rules. The eight official news items live in the web package; players
// write rows in the news table. Text is stored as plain text with paragraphs separated by
// a blank line, and the web layer validates the lengths before calling CreateNews.
const (
	// DefaultNewsLimit and MaxNewsLimit bound how many community items a list returns.
	DefaultNewsLimit = 50
	MaxNewsLimit     = 200
)

// ErrNotNewsOwner is returned when someone other than the author tries to delete a news
// item.
var ErrNotNewsOwner = errors.New("only the news author can delete it")

// NewsItem is one player-written news row: who wrote it, its tag/title/body and when it was
// posted. Mine is filled for the viewer of a query, not stored in the row.
type NewsItem struct {
	ID        int64  `json:"id"`
	AccountID int64  `json:"account_id"`
	Author    string `json:"author"`
	Tag       string `json:"tag"`
	Title     string `json:"title"`
	Body      string `json:"body"`
	CreatedAt int64  `json:"created_at"`
	Mine      bool   `json:"mine"`
}

// NormalizeNewsLimit clamps a requested page size to 1..MaxNewsLimit, using
// DefaultNewsLimit for non-positive values.
func NormalizeNewsLimit(limit int) int {
	if limit <= 0 {
		return DefaultNewsLimit
	}
	if limit > MaxNewsLimit {
		return MaxNewsLimit
	}
	return limit
}

// CreateNews stores a player's news item for accountID (signed as username) and returns it
// with Mine set. The caller validates the title, tag and body; tag defaults are the web
// layer's job too. now is the Unix time recorded as created_at.
func (s *Store) CreateNews(ctx context.Context, accountID int64, username, tag, title, body string, now int64) (NewsItem, error) {
	if tag == "" {
		tag = "Community"
	}
	res, err := s.db.ExecContext(ctx, `
		INSERT INTO news (account_id, author, tag, title, body, created_at)
		VALUES (?, ?, ?, ?, ?, ?)`, accountID, username, tag, title, body, now)
	if err != nil {
		return NewsItem{}, err
	}
	id, err := res.LastInsertId()
	if err != nil {
		return NewsItem{}, err
	}
	return NewsItem{
		ID:        id,
		AccountID: accountID,
		Author:    username,
		Tag:       tag,
		Title:     title,
		Body:      body,
		CreatedAt: now,
		Mine:      true,
	}, nil
}

// ListNews returns community news newest first (created_at descending, then id descending).
// Mine is filled for viewerAccountID. limit is clamped by NormalizeNewsLimit. The result is
// never nil so JSON encodes an empty list as [].
func (s *Store) ListNews(ctx context.Context, limit int, viewerAccountID int64) ([]NewsItem, error) {
	limit = NormalizeNewsLimit(limit)
	rows, err := s.db.QueryContext(ctx, `
		SELECT id, account_id, author, tag, title, body, created_at
		FROM news
		ORDER BY created_at DESC, id DESC
		LIMIT ?`, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]NewsItem, 0)
	for rows.Next() {
		var n NewsItem
		if err := rows.Scan(&n.ID, &n.AccountID, &n.Author, &n.Tag, &n.Title, &n.Body, &n.CreatedAt); err != nil {
			return nil, err
		}
		n.Mine = viewerAccountID > 0 && n.AccountID == viewerAccountID
		out = append(out, n)
	}
	return out, rows.Err()
}

// NewsCount is how many community news rows exist.
func (s *Store) NewsCount(ctx context.Context) (int, error) {
	var count int
	err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM news`).Scan(&count)
	return count, err
}

// DeleteNews removes a news item when accountID is its author. It returns ErrNotFound when
// the item does not exist (or is one of the official items, which have no row here) and
// ErrNotNewsOwner when it belongs to someone else.
func (s *Store) DeleteNews(ctx context.Context, id, accountID int64) error {
	res, err := s.db.ExecContext(ctx, `DELETE FROM news WHERE id = ? AND account_id = ?`, id, accountID)
	if err != nil {
		return err
	}
	affected, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if affected > 0 {
		return nil
	}
	var owner int64
	err = s.db.QueryRowContext(ctx, `SELECT account_id FROM news WHERE id = ?`, id).Scan(&owner)
	if errors.Is(err, sql.ErrNoRows) {
		return ErrNotFound
	}
	if err != nil {
		return err
	}
	return ErrNotNewsOwner
}
