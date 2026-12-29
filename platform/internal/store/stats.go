package store

import (
	"context"
	"database/sql"
	"errors"
)

// Stats is a player's career across completed matches. Ratios are derived in Go from
// the raw counters so the database keeps only facts.
type Stats struct {
	Matches          int      `json:"matches"`
	MatchWins        int      `json:"match_wins"`
	MatchLosses      int      `json:"match_losses"`
	MatchDraws       int      `json:"match_draws"`
	MapsPlayed       int      `json:"maps_played"`
	MapWins          int      `json:"map_wins"`
	MapLosses        int      `json:"map_losses"`
	MapDraws         int      `json:"map_draws"`
	Kills            int      `json:"kills"`
	Deaths           int      `json:"deaths"`
	Assists          int      `json:"assists"`
	DamageDealt      int      `json:"damage_dealt"`
	DamageTaken      int      `json:"damage_taken"`
	Captures         int      `json:"captures"`
	FlagGrabs        int      `json:"flag_grabs"`
	FlagReturns      int      `json:"flag_returns"`
	FlagDrops        int      `json:"flag_drops"`
	FlagThrows       int      `json:"flag_throws"`
	Headshots        int      `json:"headshots"`
	ShotsFired       int      `json:"shots_fired"`
	ShotsHit         int      `json:"shots_hit"`
	CleanCaps        int      `json:"clean_caps"`
	FlagCarrySeconds int      `json:"flag_carry_seconds"`
	CarrierKills     int      `json:"carrier_kills"`
	CoveringKills    int      `json:"covering_kills"`
	ReturnValue      float64  `json:"return_value"`
	KDRatio          float64  `json:"kd_ratio"`
	WinRate          float64  `json:"win_rate"`
	DamageRatio      float64  `json:"damage_ratio"`
	HeadshotRatio    float64  `json:"headshot_ratio"`
	CapsPerMap       float64  `json:"caps_per_map"`
	Accuracy         float64  `json:"accuracy"`
	PerRound         PerRound `json:"per_round"`
	Rating           Rating   `json:"rating"`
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

// WeaponStat is one weapon's totals for a player or for all players. Ratios are derived
// from the counters.
type WeaponStat struct {
	Weapon        string  `json:"weapon"`
	ShotsFired    int     `json:"shots_fired"`
	ShotsHit      int     `json:"shots_hit"`
	DamageDealt   int     `json:"damage_dealt"`
	Kills         int     `json:"kills"`
	Headshots     int     `json:"headshots"`
	Accuracy      float64 `json:"accuracy"`
	HeadshotRatio float64 `json:"headshot_ratio"`
}

// MapStat is one map's totals for a player or for all players. Gather maps count maps,
// deathmatch maps count rounds; Wins is the player's win count (zero for overall map
// tables, where there is no single player's side).
type MapStat struct {
	Map           string  `json:"map"`
	Plays         int     `json:"plays"`
	Wins          int     `json:"wins"`
	Kills         int     `json:"kills"`
	Deaths        int     `json:"deaths"`
	Assists       int     `json:"assists"`
	DamageDealt   int     `json:"damage_dealt"`
	DamageTaken   int     `json:"damage_taken"`
	Headshots     int     `json:"headshots"`
	ShotsFired    int     `json:"shots_fired"`
	ShotsHit      int     `json:"shots_hit"`
	Captures      int     `json:"captures"`
	KDRatio       float64 `json:"kd_ratio"`
	WinRate       float64 `json:"win_rate"`
	Accuracy      float64 `json:"accuracy"`
	HeadshotRatio float64 `json:"headshot_ratio"`
}

// ModeStats is the overall map and weapon breakdown for one game mode.
type ModeStats struct {
	Maps    []MapStat    `json:"maps"`
	Weapons []WeaponStat `json:"weapons"`
	Rounds  int          `json:"rounds"`
}

// OverallStats holds the site-wide equipment and map totals, gather and deathmatch kept
// apart. Only completed gathers and saved deathmatch rounds are counted.
type OverallStats struct {
	Gather     ModeStats `json:"gather"`
	Deathmatch ModeStats `json:"deathmatch"`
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
// gender, hobbies, avatar_url, privacy and updated_at) is flattened into the object; Clan is null
// when the account is not in a clan.
type Profile struct {
	Account    Account         `json:"account"`
	Private    bool            `json:"private,omitempty"`
	Stats      Stats           `json:"stats"`
	Deathmatch DeathmatchStats `json:"deathmatch"`
	ProfileDetails
	Clan              *Clan             `json:"clan"`
	SSM               SSMRating         `json:"ssm"`
	Recent            []RecentMatch     `json:"recent"`
	GatherMaps        []MapStat         `json:"gather_maps"`
	GatherWeapons     []WeaponStat      `json:"gather_weapons"`
	DeathmatchMaps    []MapStat         `json:"deathmatch_maps"`
	DeathmatchWeapons []WeaponStat      `json:"deathmatch_weapons"`
	Run               []RunProfileEntry `json:"run"`
	RopeRun           []RunProfileEntry `json:"rope_run"`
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

func (s *Store) statsTotalsFor(ctx context.Context, accountID int64) (Stats, error) {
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
		       COALESCE(SUM(pms.clean_caps), 0), COALESCE(SUM(pms.flag_carry_seconds), 0),
		       COALESCE(SUM(pms.carrier_kills), 0), COALESCE(SUM(pms.covering_kills), 0),
		       COALESCE(SUM(pms.return_value), 0),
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
		&st.CleanCaps, &st.FlagCarrySeconds, &st.CarrierKills, &st.CoveringKills,
		&st.ReturnValue,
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

// StatsFor returns an account's career totals plus the same counters as averages per
// counted round and its soldat-stats-web rating.
func (s *Store) StatsFor(ctx context.Context, accountID int64) (Stats, error) {
	st, err := s.statsTotalsFor(ctx, accountID)
	if err != nil {
		return Stats{}, err
	}
	st.PerRound = perRoundFromStats(st)
	rating, err := s.ratingForAccount(ctx, accountID)
	if err != nil {
		return Stats{}, err
	}
	st.Rating = rating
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

// scanMapStats reads the common map-stat columns in the order the queries select
// them. `wins` for an overall table can be zero; it is still one column.
func scanMapStats(rows *sql.Rows, err error) ([]MapStat, error) {
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]MapStat, 0)
	for rows.Next() {
		var m MapStat
		if err := rows.Scan(
			&m.Map, &m.Plays, &m.Wins, &m.Kills, &m.Deaths, &m.Assists,
			&m.DamageDealt, &m.DamageTaken, &m.Headshots, &m.ShotsFired, &m.ShotsHit, &m.Captures,
		); err != nil {
			return nil, err
		}
		m.KDRatio = ratio(m.Kills, m.Deaths)
		m.WinRate = ratio(m.Wins, m.Plays)
		m.Accuracy = accuracy(m.ShotsHit, m.ShotsFired)
		m.HeadshotRatio = ratio(m.Headshots, m.ShotsHit)
		out = append(out, m)
	}
	return out, rows.Err()
}

func scanWeaponStats(rows *sql.Rows, err error) ([]WeaponStat, error) {
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]WeaponStat, 0)
	for rows.Next() {
		var w WeaponStat
		if err := rows.Scan(&w.Weapon, &w.ShotsFired, &w.ShotsHit, &w.DamageDealt, &w.Kills, &w.Headshots); err != nil {
			return nil, err
		}
		w.Accuracy = accuracy(w.ShotsHit, w.ShotsFired)
		w.HeadshotRatio = ratio(w.Headshots, w.ShotsHit)
		out = append(out, w)
	}
	return out, rows.Err()
}

// GatherMapStatsFor returns a player's gather map totals.
func (s *Store) GatherMapStatsFor(ctx context.Context, accountID int64) ([]MapStat, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT mm.map_name, COUNT(*), COALESCE(SUM(CASE WHEN mm.winner_team = pms.team THEN 1 ELSE 0 END), 0),
		       COALESCE(SUM(pms.kills), 0), COALESCE(SUM(pms.deaths), 0), COALESCE(SUM(pms.assists), 0),
		       COALESCE(SUM(pms.damage_dealt), 0), COALESCE(SUM(pms.damage_taken), 0),
		       COALESCE(SUM(pms.headshots), 0), COALESCE(SUM(pms.shots_fired), 0), COALESCE(SUM(pms.shots_hit), 0),
		       COALESCE(SUM(pms.captures), 0)
		FROM player_map_stats pms
		JOIN matches m ON m.id = pms.match_id AND m.status = 'completed'
		JOIN match_maps mm ON mm.match_id = pms.match_id AND mm.map_number = pms.map_number
		WHERE pms.account_id = ?
		GROUP BY mm.map_name
		ORDER BY SUM(pms.kills) DESC, SUM(pms.damage_dealt) DESC, mm.map_name`, accountID)
	return scanMapStats(rows, err)
}

// DeathmatchMapStatsFor returns a player's deathmatch round totals by map.
func (s *Store) DeathmatchMapStatsFor(ctx context.Context, accountID int64) ([]MapStat, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT dr.map_name, COUNT(*), COALESCE(SUM(ds.won), 0),
		       COALESCE(SUM(ds.kills), 0), COALESCE(SUM(ds.deaths), 0), 0,
		       COALESCE(SUM(ds.damage_dealt), 0), COALESCE(SUM(ds.damage_taken), 0),
		       COALESCE(SUM(ds.headshots), 0), COALESCE(SUM(ds.shots_fired), 0), COALESCE(SUM(ds.shots_hit), 0), 0
		FROM deathmatch_stats ds
		JOIN deathmatch_rounds dr ON dr.id = ds.round_id
		WHERE ds.account_id = ?
		GROUP BY dr.map_name
		ORDER BY SUM(ds.kills) DESC, SUM(ds.damage_dealt) DESC, dr.map_name`, accountID)
	return scanMapStats(rows, err)
}

// GatherWeaponStatsFor returns a player's gather weapon totals.
func (s *Store) GatherWeaponStatsFor(ctx context.Context, accountID int64) ([]WeaponStat, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT gws.weapon, COALESCE(SUM(gws.shots_fired), 0), COALESCE(SUM(gws.shots_hit), 0),
		       COALESCE(SUM(gws.damage_dealt), 0), COALESCE(SUM(gws.kills), 0), COALESCE(SUM(gws.headshots), 0)
		FROM gather_weapon_stats gws
		JOIN matches m ON m.id = gws.match_id AND m.status = 'completed'
		WHERE gws.account_id = ?
		GROUP BY gws.weapon
		ORDER BY SUM(gws.kills) DESC, SUM(gws.damage_dealt) DESC, gws.weapon`, accountID)
	return scanWeaponStats(rows, err)
}

// DeathmatchWeaponStatsFor returns a player's deathmatch weapon totals.
func (s *Store) DeathmatchWeaponStatsFor(ctx context.Context, accountID int64) ([]WeaponStat, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT dws.weapon, COALESCE(SUM(dws.shots_fired), 0), COALESCE(SUM(dws.shots_hit), 0),
		       COALESCE(SUM(dws.damage_dealt), 0), COALESCE(SUM(dws.kills), 0), COALESCE(SUM(dws.headshots), 0)
		FROM deathmatch_weapon_stats dws
		WHERE dws.account_id = ?
		GROUP BY dws.weapon
		ORDER BY SUM(dws.kills) DESC, SUM(dws.damage_dealt) DESC, dws.weapon`, accountID)
	return scanWeaponStats(rows, err)
}

// OverallStatsFor returns the site-wide map and weapon totals for gathers and deathmatch
// separately, across every completed gather and every saved deathmatch round.
func (s *Store) OverallStats(ctx context.Context) (OverallStats, error) {
	var out OverallStats
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM match_maps mm JOIN matches m ON m.id = mm.match_id AND m.status = 'completed'`).Scan(&out.Gather.Rounds); err != nil {
		return OverallStats{}, err
	}
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM deathmatch_rounds`).Scan(&out.Deathmatch.Rounds); err != nil {
		return OverallStats{}, err
	}
	gatherMaps, err := s.db.QueryContext(ctx, `
		SELECT mm.map_name, COUNT(DISTINCT mm.match_id || ':' || mm.map_number), 0,
		       COALESCE(SUM(pms.kills), 0), COALESCE(SUM(pms.deaths), 0), COALESCE(SUM(pms.assists), 0),
		       COALESCE(SUM(pms.damage_dealt), 0), COALESCE(SUM(pms.damage_taken), 0),
		       COALESCE(SUM(pms.headshots), 0), COALESCE(SUM(pms.shots_fired), 0), COALESCE(SUM(pms.shots_hit), 0),
		       COALESCE(SUM(pms.captures), 0)
		FROM match_maps mm
		JOIN matches m ON m.id = mm.match_id AND m.status = 'completed'
		LEFT JOIN player_map_stats pms ON pms.match_id = mm.match_id AND pms.map_number = mm.map_number
		GROUP BY mm.map_name
		ORDER BY SUM(pms.kills) DESC, SUM(pms.damage_dealt) DESC, mm.map_name`)
	if out.Gather.Maps, err = scanMapStats(gatherMaps, err); err != nil {
		return OverallStats{}, err
	}
	gatherWeapons, err := s.db.QueryContext(ctx, `
		SELECT gws.weapon, COALESCE(SUM(gws.shots_fired), 0), COALESCE(SUM(gws.shots_hit), 0),
		       COALESCE(SUM(gws.damage_dealt), 0), COALESCE(SUM(gws.kills), 0), COALESCE(SUM(gws.headshots), 0)
		FROM gather_weapon_stats gws
		JOIN matches m ON m.id = gws.match_id AND m.status = 'completed'
		GROUP BY gws.weapon
		ORDER BY SUM(gws.kills) DESC, SUM(gws.damage_dealt) DESC, gws.weapon`)
	if out.Gather.Weapons, err = scanWeaponStats(gatherWeapons, err); err != nil {
		return OverallStats{}, err
	}
	dmMaps, err := s.db.QueryContext(ctx, `
		SELECT dr.map_name, COUNT(*), COALESCE(SUM(ds.won), 0),
		       COALESCE(SUM(ds.kills), 0), COALESCE(SUM(ds.deaths), 0), 0,
		       COALESCE(SUM(ds.damage_dealt), 0), COALESCE(SUM(ds.damage_taken), 0),
		       COALESCE(SUM(ds.headshots), 0), COALESCE(SUM(ds.shots_fired), 0), COALESCE(SUM(ds.shots_hit), 0), 0
		FROM deathmatch_rounds dr
		LEFT JOIN deathmatch_stats ds ON ds.round_id = dr.id
		GROUP BY dr.map_name
		ORDER BY SUM(ds.kills) DESC, SUM(ds.damage_dealt) DESC, dr.map_name`)
	if out.Deathmatch.Maps, err = scanMapStats(dmMaps, err); err != nil {
		return OverallStats{}, err
	}
	dmWeapons, err := s.db.QueryContext(ctx, `
		SELECT dws.weapon, COALESCE(SUM(dws.shots_fired), 0), COALESCE(SUM(dws.shots_hit), 0),
		       COALESCE(SUM(dws.damage_dealt), 0), COALESCE(SUM(dws.kills), 0), COALESCE(SUM(dws.headshots), 0)
		FROM deathmatch_weapon_stats dws
		GROUP BY dws.weapon
		ORDER BY SUM(dws.kills) DESC, SUM(dws.damage_dealt) DESC, dws.weapon`)
	if out.Deathmatch.Weapons, err = scanWeaponStats(dmWeapons, err); err != nil {
		return OverallStats{}, err
	}
	return out, nil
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
	ssm, err := s.SSMFor(ctx, id)
	if err != nil {
		return Profile{}, err
	}
	recent, err := s.RecentFor(ctx, id, 8)
	if err != nil {
		return Profile{}, err
	}
	gatherMaps, err := s.GatherMapStatsFor(ctx, id)
	if err != nil {
		return Profile{}, err
	}
	gatherWeapons, err := s.GatherWeaponStatsFor(ctx, id)
	if err != nil {
		return Profile{}, err
	}
	dmMaps, err := s.DeathmatchMapStatsFor(ctx, id)
	if err != nil {
		return Profile{}, err
	}
	dmWeapons, err := s.DeathmatchWeaponStatsFor(ctx, id)
	if err != nil {
		return Profile{}, err
	}
	run, err := s.RunProfile(ctx, id, RunMode)
	if err != nil {
		return Profile{}, err
	}
	ropeRun, err := s.RunProfile(ctx, id, RopeRunMode)
	if err != nil {
		return Profile{}, err
	}
	return Profile{
		Account: a, Stats: st, Deathmatch: dm, ProfileDetails: details, Clan: clan, SSM: ssm, Recent: recent,
		GatherMaps: gatherMaps, GatherWeapons: gatherWeapons, DeathmatchMaps: dmMaps, DeathmatchWeapons: dmWeapons,
		Run: run, RopeRun: ropeRun,
	}, nil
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
