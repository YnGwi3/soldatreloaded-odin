package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
)

// Run and Rope Run rankings. Each active official route has its own best-time board;
// the top three places are gold, silver and bronze and earn 3, 2 and 1 points. The global
// board is the sum of those current podium points across every active map. Points are
// always derived from the current bests, so a faster run moves the medals and points.

const (
	RunMode     = "run"
	RopeRunMode = "rope"
)

// RunMap is one active route revision.
type RunMap struct {
	Mode     string `json:"mode"`
	Map      string `json:"map_name"`
	Revision int    `json:"revision"`
}

// RunMapTime is one account's time on a map's active route.
type RunMapTime struct {
	Position   int     `json:"position"`
	Account    Account `json:"account"`
	Ticks      int     `json:"ticks"`
	AchievedAt int64   `json:"achieved_at"`
	Medal      string  `json:"medal,omitempty"`
	Private    bool    `json:"private,omitempty"`
}

// RunMapBoard is a map's active route and its best times, best first.
type RunMapBoard struct {
	Mode     string       `json:"mode"`
	Map      string       `json:"map_name"`
	Revision int          `json:"revision"`
	Entries  []RunMapTime `json:"entries"`
}

// RunRankingEntry is one account on a mode's global board: its current podium points
// and how many medals make them up.
type RunRankingEntry struct {
	Account Account `json:"account"`
	Points  int     `json:"points"`
	Gold    int     `json:"gold"`
	Silver  int     `json:"silver"`
	Bronze  int     `json:"bronze"`
	Private bool    `json:"private,omitempty"`
}

// RunProfileEntry is one account's own time and current place on a map.
type RunProfileEntry struct {
	Mode       string `json:"mode"`
	Map        string `json:"map_name"`
	Revision   int    `json:"revision"`
	Ticks      int    `json:"ticks"`
	AchievedAt int64  `json:"achieved_at"`
	Position   int    `json:"position"`
	Points     int    `json:"points"`
	Medal      string `json:"medal,omitempty"`
}

func validRunMode(mode string) bool {
	return mode == RunMode || mode == RopeRunMode
}

func runMedal(place int) string {
	switch place {
	case 1:
		return "gold"
	case 2:
		return "silver"
	case 3:
		return "bronze"
	}
	return ""
}

func runPoints(place int) int {
	switch place {
	case 1:
		return 3
	case 2:
		return 2
	case 3:
		return 1
	}
	return 0
}

// RunMaps returns the active routes for a mode, in map-name order.
func (s *Store) RunMaps(ctx context.Context, mode string) ([]RunMap, error) {
	if !validRunMode(mode) {
		return nil, fmt.Errorf("unknown run mode %q", mode)
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT mode, map_name, revision
		FROM run_routes
		WHERE mode = ? AND active = 1
		ORDER BY map_name COLLATE NOCASE`, mode)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]RunMap, 0)
	for rows.Next() {
		var m RunMap
		if err := rows.Scan(&m.Mode, &m.Map, &m.Revision); err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

// RunMapBoard returns one map's active board: its revision and the fastest accounts.
// A map without an active route is an empty board, not an error.
func (s *Store) RunMapBoard(ctx context.Context, mode, mapName string, limit int) (RunMapBoard, error) {
	if !validRunMode(mode) {
		return RunMapBoard{}, fmt.Errorf("unknown run mode %q", mode)
	}
	if limit <= 0 || limit > 200 {
		limit = 100
	}
	board := RunMapBoard{Mode: mode, Map: mapName, Entries: make([]RunMapTime, 0)}
	err := s.db.QueryRowContext(ctx, `
		SELECT revision FROM run_routes
		WHERE mode = ? AND map_name = ? AND active = 1
		LIMIT 1`, mode, mapName).Scan(&board.Revision)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			// No active route yet: the board is simply empty.
			return board, nil
		}
		return RunMapBoard{}, err
	}
	rows, err := s.db.QueryContext(ctx, `
		WITH ranked AS (
			SELECT b.account_id, b.ticks, b.achieved_at,
			       ROW_NUMBER() OVER (ORDER BY b.ticks ASC, b.achieved_at ASC, b.account_id ASC) AS place
			FROM run_bests b
			JOIN run_routes r
			  ON r.mode = b.mode AND r.map_name = b.map_name AND r.revision = b.revision AND r.active = 1
			WHERE b.mode = ? AND b.map_name = ?
		)
		SELECT `+accountColumns+`, ranked.place, ranked.ticks, ranked.achieved_at
		FROM ranked
		JOIN accounts a ON a.id = ranked.account_id
		`+accountHonourJoin+`
		WHERE ranked.place <= ?
		ORDER BY ranked.place`, mode, mapName, limit)
	if err != nil {
		return RunMapBoard{}, err
	}
	defer rows.Close()
	for rows.Next() {
		var e RunMapTime
		if err := rows.Scan(accountScanTargets(&e.Account, &e.Position, &e.Ticks, &e.AchievedAt)...); err != nil {
			return RunMapBoard{}, err
		}
		e.Account.HonourScore = e.Account.Honour - e.Account.Dishonour
		e.Medal = runMedal(e.Position)
		board.Entries = append(board.Entries, e)
	}
	return board, rows.Err()
}

// RunLeaderboard returns a mode's global board: the sum of current gold/silver/bronze
// points across every active map, ordered by points and then medal counts.
func (s *Store) RunLeaderboard(ctx context.Context, mode string, limit int) ([]RunRankingEntry, error) {
	if !validRunMode(mode) {
		return nil, fmt.Errorf("unknown run mode %q", mode)
	}
	if limit <= 0 || limit > 200 {
		limit = 100
	}
	rows, err := s.db.QueryContext(ctx, `
		WITH podium AS (
			SELECT b.account_id,
			       ROW_NUMBER() OVER (
			           PARTITION BY b.mode, b.map_name, b.revision
			           ORDER BY b.ticks ASC, b.achieved_at ASC, b.account_id ASC
			       ) AS place
			FROM run_bests b
			JOIN run_routes r
			  ON r.mode = b.mode AND r.map_name = b.map_name AND r.revision = b.revision AND r.active = 1
			WHERE b.mode = ?
		)
		SELECT `+accountColumns+`,
		       SUM(CASE podium.place WHEN 1 THEN 3 WHEN 2 THEN 2 WHEN 3 THEN 1 ELSE 0 END) AS points,
		       SUM(CASE podium.place WHEN 1 THEN 1 ELSE 0 END) AS gold,
		       SUM(CASE podium.place WHEN 2 THEN 1 ELSE 0 END) AS silver,
		       SUM(CASE podium.place WHEN 3 THEN 1 ELSE 0 END) AS bronze
		FROM podium
		JOIN accounts a ON a.id = podium.account_id
		`+accountHonourJoin+`
		WHERE podium.place <= 3
		GROUP BY a.id
		ORDER BY points DESC, gold DESC, silver DESC, bronze DESC, a.username COLLATE NOCASE
		LIMIT ?`, mode, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]RunRankingEntry, 0)
	for rows.Next() {
		var e RunRankingEntry
		if err := rows.Scan(accountScanTargets(&e.Account, &e.Points, &e.Gold, &e.Silver, &e.Bronze)...); err != nil {
			return nil, err
		}
		e.Account.HonourScore = e.Account.Honour - e.Account.Dishonour
		out = append(out, e)
	}
	return out, rows.Err()
}

// RunProfile returns an account's current times and places on every active map of a
// mode. The place counts every account with a best on that route.
func (s *Store) RunProfile(ctx context.Context, accountID int64, mode string) ([]RunProfileEntry, error) {
	if !validRunMode(mode) {
		return nil, fmt.Errorf("unknown run mode %q", mode)
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT b.mode, b.map_name, b.revision, b.ticks, b.achieved_at,
		       (SELECT COUNT(*) + 1
		        FROM run_bests other
		        WHERE other.mode = b.mode AND other.map_name = b.map_name AND other.revision = b.revision
		          AND (other.ticks < b.ticks
		               OR (other.ticks = b.ticks AND other.achieved_at < b.achieved_at)
		               OR (other.ticks = b.ticks AND other.achieved_at = b.achieved_at AND other.account_id < b.account_id)))
		       AS place
		FROM run_bests b
		JOIN run_routes r
		  ON r.mode = b.mode AND r.map_name = b.map_name AND r.revision = b.revision AND r.active = 1
		WHERE b.account_id = ? AND b.mode = ?
		ORDER BY b.map_name COLLATE NOCASE`, accountID, mode)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]RunProfileEntry, 0)
	for rows.Next() {
		var e RunProfileEntry
		if err := rows.Scan(&e.Mode, &e.Map, &e.Revision, &e.Ticks, &e.AchievedAt, &e.Position); err != nil {
			return nil, err
		}
		e.Points = runPoints(e.Position)
		e.Medal = runMedal(e.Position)
		out = append(out, e)
	}
	return out, rows.Err()
}
