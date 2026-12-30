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
	if err := migrateLegacyTableNames(db); err != nil {
		db.Close()
		return nil, fmt.Errorf("migrate legacy tables: %w", err)
	}
	if _, err := db.Exec(schema); err != nil {
		db.Close()
		return nil, fmt.Errorf("create schema: %w", err)
	}
	if err := migrateSchema(db); err != nil {
		db.Close()
		return nil, fmt.Errorf("migrate schema: %w", err)
	}
	return &Store{db: db}, nil
}

func tableExists(db *sql.DB, name string) (bool, error) {
	var count int
	if err := db.QueryRow(`SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?`, name).Scan(&count); err != nil {
		return false, err
	}
	return count > 0, nil
}

// migrateLegacyTableNames moves databases created with the old Super Soldat Mates
// table names onto the current ssm_* tables before schema.sql creates any missing ones.
func migrateLegacyTableNames(db *sql.DB) error {
	for _, pair := range [][2]string{
		{"ssf3_ratings", "ssm_ratings"},
		{"ssf3_matches", "ssm_matches"},
	} {
		oldName, newName := pair[0], pair[1]
		oldExists, err := tableExists(db, oldName)
		if err != nil {
			return err
		}
		if !oldExists {
			continue
		}
		newExists, err := tableExists(db, newName)
		if err != nil {
			return err
		}
		if newExists {
			if _, err := db.Exec(`DROP TABLE ` + oldName); err != nil {
				return err
			}
			continue
		}
		if _, err := db.Exec(`ALTER TABLE ` + oldName + ` RENAME TO ` + newName); err != nil {
			return err
		}
	}
	for _, index := range []string{
		"ssf3_matches_ended", "ssf3_matches_winner", "ssf3_matches_loser", "ssf3_ratings_mmr",
	} {
		if _, err := db.Exec(`DROP INDEX IF EXISTS ` + index); err != nil {
			return err
		}
	}
	return nil
}

func columnExists(db *sql.DB, table, column string) (bool, error) {
	rows, err := db.Query(`PRAGMA table_info(` + table + `)`)
	if err != nil {
		return false, err
	}
	defer rows.Close()
	for rows.Next() {
		var cid, notNull, pk int
		var name, kind string
		var defaultValue sql.NullString
		if err := rows.Scan(&cid, &name, &kind, &notNull, &defaultValue, &pk); err != nil {
			return false, err
		}
		if name == column {
			return true, nil
		}
	}
	if err := rows.Err(); err != nil {
		return false, err
	}
	return false, nil
}

// migrateSchema adds columns introduced after a database was first created. Existing
// displayed gather MMRs are preserved by deriving their initial TrueSkill mean. Fresh
// databases already have every column from schema.sql.
func migrateSchema(db *sql.DB) error {
	hasMu, err := columnExists(db, "accounts", "mmr_mu")
	if err != nil {
		return err
	}
	hasSigma, err := columnExists(db, "accounts", "mmr_sigma")
	if err != nil {
		return err
	}
	hasAssists, err := columnExists(db, "player_map_stats", "assists")
	if err != nil {
		return err
	}
	hasDeathmatchWins, err := columnExists(db, "deathmatch_stats", "won")
	if err != nil {
		return err
	}
	hasProfilePrivacy, err := columnExists(db, "account_profiles", "privacy_level")
	if err != nil {
		return err
	}
	hasBannedAt, err := columnExists(db, "accounts", "banned_at")
	if err != nil {
		return err
	}
	hasBanReason, err := columnExists(db, "accounts", "ban_reason")
	if err != nil {
		return err
	}

	addedMu := false
	if !hasMu {
		if _, err := db.Exec(`ALTER TABLE accounts ADD COLUMN mmr_mu REAL NOT NULL DEFAULT 25.0`); err != nil {
			return err
		}
		addedMu = true
	}
	if !hasSigma {
		if _, err := db.Exec(`ALTER TABLE accounts ADD COLUMN mmr_sigma REAL NOT NULL DEFAULT 8.333333333333334`); err != nil {
			return err
		}
	}
	if !hasAssists {
		if _, err := db.Exec(`ALTER TABLE player_map_stats ADD COLUMN assists INTEGER NOT NULL DEFAULT 0`); err != nil {
			return err
		}
	}
	if !hasDeathmatchWins {
		if _, err := db.Exec(`ALTER TABLE deathmatch_stats ADD COLUMN won INTEGER NOT NULL DEFAULT 0`); err != nil {
			return err
		}
		// Old rounds did not store a winner: the most kills won the map (ties shared it).
		if _, err := db.Exec(`
			UPDATE deathmatch_stats SET won = 1
			WHERE kills > 0 AND kills = (
				SELECT MAX(other.kills) FROM deathmatch_stats other
				WHERE other.round_id = deathmatch_stats.round_id
			)`); err != nil {
			return err
		}
	}
	if !hasProfilePrivacy {
		if _, err := db.Exec(`ALTER TABLE account_profiles ADD COLUMN privacy_level TEXT NOT NULL DEFAULT 'public' CHECK (privacy_level IN ('public', 'friends', 'private'))`); err != nil {
			return err
		}
	}
	if !hasBannedAt {
		if _, err := db.Exec(`ALTER TABLE accounts ADD COLUMN banned_at INTEGER NOT NULL DEFAULT 0`); err != nil {
			return err
		}
	}
	if !hasBanReason {
		if _, err := db.Exec(`ALTER TABLE accounts ADD COLUMN ban_reason TEXT NOT NULL DEFAULT ''`); err != nil {
			return err
		}
	}
	if addedMu {
		if _, err := db.Exec(`UPDATE accounts SET mmr_mu = 25.0 + (mmr - 1000) / 8.0`); err != nil {
			return err
		}
	}
	// Per-round score inputs added for the soldat-stats-web rating: clean captures, time
	// carrying the enemy flag, kills of the enemy carrier, kills covering a teammate's
	// flag run (credited only on a capture), and the returns' cap-equivalent value.
	scoringColumns := []struct {
		name string
		sql  string
	}{
		{"clean_caps", `ALTER TABLE player_map_stats ADD COLUMN clean_caps INTEGER NOT NULL DEFAULT 0`},
		{"flag_carry_seconds", `ALTER TABLE player_map_stats ADD COLUMN flag_carry_seconds INTEGER NOT NULL DEFAULT 0`},
		{"carrier_kills", `ALTER TABLE player_map_stats ADD COLUMN carrier_kills INTEGER NOT NULL DEFAULT 0`},
		{"covering_kills", `ALTER TABLE player_map_stats ADD COLUMN covering_kills INTEGER NOT NULL DEFAULT 0`},
		{"return_value", `ALTER TABLE player_map_stats ADD COLUMN return_value REAL NOT NULL DEFAULT 0`},
	}
	for _, col := range scoringColumns {
		has, err := columnExists(db, "player_map_stats", col.name)
		if err != nil {
			return err
		}
		if has {
			continue
		}
		if _, err := db.Exec(col.sql); err != nil {
			return err
		}
	}
	ssmColumns := []struct {
		name string
		sql  string
	}{
		{"mu", `ALTER TABLE ssm_ratings ADD COLUMN mu REAL NOT NULL DEFAULT 25.0`},
		{"sigma", `ALTER TABLE ssm_ratings ADD COLUMN sigma REAL NOT NULL DEFAULT 8.333333333333334`},
		{"kills", `ALTER TABLE ssm_ratings ADD COLUMN kills INTEGER NOT NULL DEFAULT 0`},
		{"deaths", `ALTER TABLE ssm_ratings ADD COLUMN deaths INTEGER NOT NULL DEFAULT 0`},
		{"damage_dealt", `ALTER TABLE ssm_ratings ADD COLUMN damage_dealt INTEGER NOT NULL DEFAULT 0`},
		{"damage_taken", `ALTER TABLE ssm_ratings ADD COLUMN damage_taken INTEGER NOT NULL DEFAULT 0`},
		{"headshots", `ALTER TABLE ssm_ratings ADD COLUMN headshots INTEGER NOT NULL DEFAULT 0`},
		{"shots_fired", `ALTER TABLE ssm_ratings ADD COLUMN shots_fired INTEGER NOT NULL DEFAULT 0`},
		{"shots_hit", `ALTER TABLE ssm_ratings ADD COLUMN shots_hit INTEGER NOT NULL DEFAULT 0`},
	}
	addedSSMMu := false
	for _, col := range ssmColumns {
		has, err := columnExists(db, "ssm_ratings", col.name)
		if err != nil {
			return err
		}
		if has {
			continue
		}
		if _, err := db.Exec(col.sql); err != nil {
			return err
		}
		if col.name == "mu" {
			addedSSMMu = true
		}
	}
	if addedSSMMu {
		if _, err := db.Exec(`UPDATE ssm_ratings SET mu = 25.0 + (mmr - 1000) / 8.0`); err != nil {
			return err
		}
	}
	// Clips gained a web-playable MP4 (video) and, later, the original uploaded MJPEG AVI
	// (source) and game-sounds WAV (game_audio) beside their demo and voice. Existing clips
	// keep NULL (and so their has_* flags stay false) until a new clip is uploaded with them.
	clipAddedColumns := []struct {
		name string
		sql  string
	}{
		{"video", `ALTER TABLE clips ADD COLUMN video BLOB`},
		{"source", `ALTER TABLE clips ADD COLUMN source BLOB`},
		{"game_audio", `ALTER TABLE clips ADD COLUMN game_audio BLOB`},
	}
	for _, col := range clipAddedColumns {
		has, err := columnExists(db, "clips", col.name)
		if err != nil {
			return err
		}
		if has {
			continue
		}
		if _, err := db.Exec(col.sql); err != nil {
			return err
		}
	}
	return nil
}

func (s *Store) Close() error { return s.db.Close() }

func (s *Store) DB() *sql.DB { return s.db }

// Account is a player's login, rating and received honour totals. Username is unique
// case-insensitively. Honour and Dishonour count the votes received, and HonourScore is
// honour minus dishonour.
type Account struct {
	ID          int64  `json:"id"`
	Username    string `json:"username"`
	MMR         int    `json:"mmr"`
	MMRGames    int    `json:"mmr_games"`
	CreatedAt   int64  `json:"created_at"`
	LastSeenAt  int64  `json:"last_seen_at"`
	Honour      int    `json:"honour"`
	Dishonour   int    `json:"dishonour"`
	HonourScore int    `json:"honour_score"`
	BannedAt    int64  `json:"-"` // > 0 when banned from playing by the admin panel
	BanReason   string `json:"-"` // shown to the account and the admin panel, not public APIs
}

// accountColumns is the SELECT list every query feeding Account uses. Such queries alias
// accounts to a and include accountHonourJoin, so the honour totals are always filled in.
const accountColumns = `a.id, a.username, a.mmr, a.mmr_games, a.created_at, a.last_seen_at,
		COALESCE(h.honours, 0), COALESCE(h.dishonours, 0), a.banned_at, a.ban_reason`

// accountHonourJoin sums each account's received honours and dishonours over
// gather_honours. Accounts with no votes get zeroes from the COALESCEs in accountColumns.
const accountHonourJoin = `LEFT JOIN (
		SELECT target_account_id,
		       SUM(CASE WHEN kind = 'honour' THEN 1 ELSE 0 END) AS honours,
		       SUM(CASE WHEN kind = 'dishonour' THEN 1 ELSE 0 END) AS dishonours
		FROM gather_honours
		GROUP BY target_account_id
	) h ON h.target_account_id = a.id`

// accountScanTargets is the scan order matching accountColumns, followed by the extra
// columns a query selects after them.
func accountScanTargets(a *Account, extra ...any) []any {
	targets := []any{&a.ID, &a.Username, &a.MMR, &a.MMRGames, &a.CreatedAt, &a.LastSeenAt, &a.Honour, &a.Dishonour, &a.BannedAt, &a.BanReason}
	return append(targets, extra...)
}

func scanAccount(row interface{ Scan(...any) error }) (Account, error) {
	var a Account
	if err := row.Scan(accountScanTargets(&a)...); err != nil {
		return Account{}, err
	}
	a.HonourScore = a.Honour - a.Dishonour
	return a, nil
}

func (s *Store) AccountByID(ctx context.Context, id int64) (Account, error) {
	return scanAccount(s.db.QueryRowContext(ctx, `
		SELECT `+accountColumns+`
		FROM accounts a
		`+accountHonourJoin+`
		WHERE a.id = ?`, id))
}

func (s *Store) AccountByUsername(ctx context.Context, username string) (Account, error) {
	return scanAccount(s.db.QueryRowContext(ctx, `
		SELECT `+accountColumns+`
		FROM accounts a
		`+accountHonourJoin+`
		WHERE a.username = ? COLLATE NOCASE`, username))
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
		SELECT `+accountColumns+`
		FROM accounts a
		`+accountHonourJoin+`
		ORDER BY a.mmr DESC, a.mmr_games DESC, a.username COLLATE NOCASE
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

// DeathmatchEntry is one player on the deathmatch ranking: their account and their
// career counters from the waiting-room rounds.
type DeathmatchEntry struct {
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

// DeathmatchLeaderboard ranks accounts that have played at least one deathmatch round by
// rounds won, then total kills, then fewer deaths, then case-insensitively by username.
// Accounts with no deathmatch rows are left out.
func (s *Store) DeathmatchLeaderboard(ctx context.Context, limit int) ([]DeathmatchEntry, error) {
	if limit <= 0 || limit > 200 {
		limit = 50
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT `+accountColumns+`,
		       totals.kills, totals.deaths, totals.rounds, totals.wins, COALESCE(dr.mmr, 1000)
		FROM (
			SELECT account_id,
			       SUM(kills) AS kills, SUM(deaths) AS deaths,
			       COUNT(DISTINCT round_id) AS rounds, SUM(won) AS wins
			FROM deathmatch_stats
			GROUP BY account_id
		) totals
		JOIN accounts a ON a.id = totals.account_id
		LEFT JOIN deathmatch_ratings dr ON dr.account_id = totals.account_id
		`+accountHonourJoin+`
		ORDER BY COALESCE(dr.mmr, 1000) DESC, totals.wins DESC, totals.kills DESC, totals.deaths ASC, a.username COLLATE NOCASE
		LIMIT ?`, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]DeathmatchEntry, 0)
	for rows.Next() {
		var e DeathmatchEntry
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
