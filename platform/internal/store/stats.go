package store

import (
	"context"
	"database/sql"
	"errors"
)

// Stats is a player's career across completed matches. Ratios are derived in Go from
// the raw counters so the database keeps only facts.
type Stats struct {
	Matches       int     `json:"matches"`
	MatchWins     int     `json:"match_wins"`
	MatchLosses   int     `json:"match_losses"`
	MatchDraws    int     `json:"match_draws"`
	MapsPlayed    int     `json:"maps_played"`
	MapWins       int     `json:"map_wins"`
	MapLosses     int     `json:"map_losses"`
	MapDraws      int     `json:"map_draws"`
	Kills         int     `json:"kills"`
	Deaths        int     `json:"deaths"`
	Assists       int     `json:"assists"`
	DamageDealt   int     `json:"damage_dealt"`
	DamageTaken   int     `json:"damage_taken"`
	Captures      int     `json:"captures"`
	FlagGrabs     int     `json:"flag_grabs"`
	FlagReturns   int     `json:"flag_returns"`
	FlagDrops     int     `json:"flag_drops"`
	FlagThrows    int     `json:"flag_throws"`
	Headshots     int     `json:"headshots"`
	ShotsFired    int     `json:"shots_fired"`
	ShotsHit      int     `json:"shots_hit"`
	KDRatio       float64 `json:"kd_ratio"`
	WinRate       float64 `json:"win_rate"`
	DamageRatio   float64 `json:"damage_ratio"`
	HeadshotRatio float64 `json:"headshot_ratio"`
	CapsPerMap    float64 `json:"caps_per_map"`
	Accuracy      float64 `json:"accuracy"`
}

// DeathmatchStats is a player's career across waiting-room deathmatch rounds. Rounds are
// counted distinctly: deathmatch_stats has one row per player per round. Ratios are
// derived in Go from the raw counters, like Stats.
type DeathmatchStats struct {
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

// RecentMap is one map in a player's recent match.
type RecentMap struct {
	Number   int    `json:"number"`
	Name     string `json:"name"`
	Winner   string `json:"winner"`
	Alpha    int    `json:"alpha_caps"`
	Bravo    int    `json:"bravo_caps"`
	Kills    int    `json:"kills"`
	Deaths   int    `json:"deaths"`
	Captures int    `json:"captures"`
}

// RecentMatch is one completed gather, as one of its players sees it.
type RecentMatch struct {
	ID        int64       `json:"id"`
	EndedAt   int64       `json:"ended_at"`
	Team      string      `json:"team"`
	Winner    string      `json:"winner"`
	AlphaWins int         `json:"alpha_wins"`
	BravoWins int         `json:"bravo_wins"`
	DrawnMaps int         `json:"drawn_maps"`
	Maps      []RecentMap `json:"maps"`
}

// Profile is what the account and profile pages show. The public social part (faction,
// gender, hobbies, avatar_url and updated_at) is flattened into the object; Clan is null
// when the account is not in a clan.
type Profile struct {
	Account    Account         `json:"account"`
	Stats      Stats           `json:"stats"`
	Deathmatch DeathmatchStats `json:"deathmatch"`
	ProfileDetails
	Clan   *Clan         `json:"clan"`
	SSF3   SSF3Rating    `json:"ssf3"`
	Recent []RecentMatch `json:"recent"`
}

// Overview is the small set of totals the landing page shows.
type Overview struct {
	Players    int64 `json:"players"`
	Matches    int64 `json:"matches"`
	MapsPlayed int64 `json:"maps_played"`
	Captures   int64 `json:"captures"`
}

// GatherSummary is one completed gather, without a particular player's view.
type GatherSummary struct {
	ID        int64    `json:"id"`
	EndedAt   int64    `json:"ended_at"`
	Winner    string   `json:"winner"`
	AlphaWins int      `json:"alpha_wins"`
	BravoWins int      `json:"bravo_wins"`
	DrawnMaps int      `json:"drawn_maps"`
	Maps      []string `json:"maps"`
}

func ratio(numerator, denominator int) float64 {
	if denominator <= 0 {
		if numerator > 0 {
			return float64(numerator)
		}
		return 0
	}
	return float64(numerator) / float64(denominator)
}

func accuracy(hits, fired int) float64 {
	if fired <= 0 {
		return 0
	}
	value := float64(hits) / float64(fired)
	if value > 1 {
		return 1
	}
	return value
}

func (s *Store) StatsFor(ctx context.Context, accountID int64) (Stats, error) {
	var st Stats
	if err := s.db.QueryRowContext(ctx, `
		SELECT COUNT(*),
		       COALESCE(SUM(pms.kills), 0), COALESCE(SUM(pms.deaths), 0),
		       COALESCE(SUM(pms.assists), 0),
		       COALESCE(SUM(pms.damage_dealt), 0), COALESCE(SUM(pms.damage_taken), 0),
		       COALESCE(SUM(pms.captures), 0),
		       COALESCE(SUM(pms.flag_grabs), 0), COALESCE(SUM(pms.flag_returns), 0),
		       COALESCE(SUM(pms.flag_drops), 0), COALESCE(SUM(pms.flag_throws), 0),
		       COALESCE(SUM(pms.headshots), 0),
		       COALESCE(SUM(pms.shots_fired), 0), COALESCE(SUM(pms.shots_hit), 0),
		       COALESCE(SUM(CASE WHEN mm.winner_team = pms.team THEN 1 ELSE 0 END), 0),
		       COALESCE(SUM(CASE WHEN mm.winner_team IN ('alpha', 'bravo') AND mm.winner_team <> pms.team THEN 1 ELSE 0 END), 0),
		       COALESCE(SUM(CASE WHEN mm.winner_team = 'draw' THEN 1 ELSE 0 END), 0)
		FROM player_map_stats pms
		JOIN matches m ON m.id = pms.match_id AND m.status = 'completed'
		JOIN match_maps mm ON mm.match_id = pms.match_id AND mm.map_number = pms.map_number
		WHERE pms.account_id = ?`, accountID).Scan(
		&st.MapsPlayed, &st.Kills, &st.Deaths, &st.Assists, &st.DamageDealt, &st.DamageTaken,
		&st.Captures, &st.FlagGrabs, &st.FlagReturns, &st.FlagDrops, &st.FlagThrows,
		&st.Headshots, &st.ShotsFired, &st.ShotsHit,
		&st.MapWins, &st.MapLosses, &st.MapDraws,
	); err != nil {
		return Stats{}, err
	}
	if err := s.db.QueryRowContext(ctx, `
		SELECT COUNT(*),
		       COALESCE(SUM(CASE WHEN m.winner_team = mp.team THEN 1 ELSE 0 END), 0),
		       COALESCE(SUM(CASE WHEN m.winner_team = 'draw' THEN 1 ELSE 0 END), 0)
		FROM match_players mp
		JOIN matches m ON m.id = mp.match_id AND m.status = 'completed'
		WHERE mp.account_id = ?`, accountID).Scan(&st.Matches, &st.MatchWins, &st.MatchDraws); err != nil {
		return Stats{}, err
	}
	st.MatchLosses = st.Matches - st.MatchWins - st.MatchDraws
	st.KDRatio = ratio(st.Kills, st.Deaths)
	st.WinRate = ratio(st.MatchWins, st.Matches)
	st.DamageRatio = ratio(st.DamageDealt, st.DamageTaken)
	st.HeadshotRatio = ratio(st.Headshots, st.ShotsHit)
	st.CapsPerMap = ratio(st.Captures, st.MapsPlayed)
	st.Accuracy = accuracy(st.ShotsHit, st.ShotsFired)
	return st, nil
}

// DeathmatchStatsFor sums an account's deathmatch career. An account that never played a
// deathmatch round gets zeroes and zero ratios.
func (s *Store) DeathmatchStatsFor(ctx context.Context, accountID int64) (DeathmatchStats, error) {
	var st DeathmatchStats
	if err := s.db.QueryRowContext(ctx, `
		SELECT COUNT(DISTINCT round_id),
		       COALESCE(SUM(kills), 0), COALESCE(SUM(deaths), 0),
		       COALESCE(SUM(won), 0),
		       COALESCE(SUM(damage_dealt), 0), COALESCE(SUM(damage_taken), 0),
		       COALESCE(SUM(headshots), 0),
		       COALESCE(SUM(shots_fired), 0), COALESCE(SUM(shots_hit), 0)
		FROM deathmatch_stats
		WHERE account_id = ?`, accountID).Scan(
		&st.Rounds, &st.Kills, &st.Deaths, &st.Wins, &st.DamageDealt, &st.DamageTaken,
		&st.Headshots, &st.ShotsFired, &st.ShotsHit,
	); err != nil {
		return DeathmatchStats{}, err
	}
	st.KDRatio = ratio(st.Kills, st.Deaths)
	st.WinRate = ratio(st.Wins, st.Rounds)
	st.DamageRatio = ratio(st.DamageDealt, st.DamageTaken)
	st.Accuracy = accuracy(st.ShotsHit, st.ShotsFired)
	st.HeadshotRatio = ratio(st.Headshots, st.ShotsHit)
	if st.Rounds > 0 {
		if err := s.db.QueryRowContext(ctx, `
			SELECT COALESCE((SELECT mmr FROM deathmatch_ratings WHERE account_id = ?), 1000)`,
			accountID).Scan(&st.MMR); err != nil {
			return DeathmatchStats{}, err
		}
	}
	return st, nil
}

func (s *Store) RecentFor(ctx context.Context, accountID int64, limit int) ([]RecentMatch, error) {
	if limit <= 0 || limit > 50 {
		limit = 8
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT m.id, m.ended_at, mp.team, COALESCE(m.winner_team, ''),
		       m.alpha_wins, m.bravo_wins, m.drawn_maps
		FROM match_players mp
		JOIN matches m ON m.id = mp.match_id AND m.status = 'completed'
		WHERE mp.account_id = ?
		ORDER BY m.ended_at DESC, m.id DESC
		LIMIT ?`, accountID, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []RecentMatch
	for rows.Next() {
		var m RecentMatch
		if err := rows.Scan(&m.ID, &m.EndedAt, &m.Team, &m.Winner, &m.AlphaWins, &m.BravoWins, &m.DrawnMaps); err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	for i := range out {
		maps, err := s.matchMapsFor(ctx, out[i].ID, accountID)
		if err != nil {
			return nil, err
		}
		out[i].Maps = maps
	}
	return out, nil
}

func (s *Store) matchMapsFor(ctx context.Context, matchID, accountID int64) ([]RecentMap, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT mm.map_number, mm.map_name, COALESCE(mm.winner_team, ''),
		       mm.alpha_caps, mm.bravo_caps,
		       COALESCE(pms.kills, 0), COALESCE(pms.deaths, 0), COALESCE(pms.captures, 0)
		FROM match_maps mm
		LEFT JOIN player_map_stats pms
		       ON pms.match_id = mm.match_id AND pms.map_number = mm.map_number AND pms.account_id = ?
		WHERE mm.match_id = ?
		ORDER BY mm.map_number`, accountID, matchID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []RecentMap
	for rows.Next() {
		var m RecentMap
		if err := rows.Scan(&m.Number, &m.Name, &m.Winner, &m.Alpha, &m.Bravo, &m.Kills, &m.Deaths, &m.Captures); err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

func (s *Store) ProfileByID(ctx context.Context, id int64) (Profile, error) {
	a, err := s.AccountByID(ctx, id)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return Profile{}, ErrNotFound
		}
		return Profile{}, err
	}
	st, err := s.StatsFor(ctx, id)
	if err != nil {
		return Profile{}, err
	}
	dm, err := s.DeathmatchStatsFor(ctx, id)
	if err != nil {
		return Profile{}, err
	}
	details, err := s.ProfileDetailsFor(ctx, id)
	if err != nil {
		return Profile{}, err
	}
	clan, err := s.ClanForAccount(ctx, id)
	if err != nil {
		return Profile{}, err
	}
	ssf3, err := s.SSF3For(ctx, id)
	if err != nil {
		return Profile{}, err
	}
	recent, err := s.RecentFor(ctx, id, 8)
	if err != nil {
		return Profile{}, err
	}
	return Profile{Account: a, Stats: st, Deathmatch: dm, ProfileDetails: details, Clan: clan, SSF3: ssf3, Recent: recent}, nil
}

func (s *Store) ProfileByUsername(ctx context.Context, username string) (Profile, error) {
	a, err := s.AccountByUsername(ctx, username)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return Profile{}, ErrNotFound
		}
		return Profile{}, err
	}
	return s.ProfileByID(ctx, a.ID)
}

func (s *Store) Overview(ctx context.Context) (Overview, error) {
	var o Overview
	err := s.db.QueryRowContext(ctx, `
		SELECT
			(SELECT COUNT(*) FROM accounts),
			(SELECT COUNT(*) FROM matches WHERE status = 'completed'),
			(SELECT COUNT(*) FROM match_maps mm JOIN matches m ON m.id = mm.match_id WHERE m.status = 'completed'),
			(SELECT COALESCE(SUM(captures), 0) FROM player_map_stats pms
			 JOIN matches m ON m.id = pms.match_id WHERE m.status = 'completed')`).
		Scan(&o.Players, &o.Matches, &o.MapsPlayed, &o.Captures)
	return o, err
}

func (s *Store) RecentGathers(ctx context.Context, limit int) ([]GatherSummary, error) {
	if limit <= 0 || limit > 20 {
		limit = 5
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT id, ended_at, COALESCE(winner_team, ''), alpha_wins, bravo_wins, drawn_maps
		FROM matches WHERE status = 'completed'
		ORDER BY ended_at DESC, id DESC LIMIT ?`, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []GatherSummary
	for rows.Next() {
		var g GatherSummary
		if err := rows.Scan(&g.ID, &g.EndedAt, &g.Winner, &g.AlphaWins, &g.BravoWins, &g.DrawnMaps); err != nil {
			return nil, err
		}
		out = append(out, g)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	for i := range out {
		rows, err := s.db.QueryContext(ctx, `SELECT map_name FROM match_maps WHERE match_id = ? ORDER BY map_number`, out[i].ID)
		if err != nil {
			return nil, err
		}
		for rows.Next() {
			var name string
			if err := rows.Scan(&name); err != nil {
				rows.Close()
				return nil, err
			}
			out[i].Maps = append(out[i].Maps, name)
		}
		err = rows.Err()
		rows.Close()
		if err != nil {
			return nil, err
		}
	}
	return out, nil
}
