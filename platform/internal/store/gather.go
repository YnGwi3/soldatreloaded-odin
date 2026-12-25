package store

import (
	"context"
	"database/sql"
	"errors"
)

// GatherDetail is one completed gather as the public gather page shows it: the series
// result, the six players and each map with its per-player stats and heatmap events.
type GatherDetail struct {
	ID         int64
	StartedAt  int64
	EndedAt    int64
	Winner     string
	AlphaWins  int
	BravoWins  int
	DrawnMaps  int
	MapsPlayed int
	Players    []GatherDetailPlayer
	Maps       []GatherDetailMap
}

type GatherDetailPlayer struct {
	AccountID int64
	Username  string
	Team      string
	Private   bool
	Captain   bool
	MMRBefore int
	MMRAfter  *int
	Score     float64
	MVP       bool
}

type GatherDetailMap struct {
	Number          int
	Name            string
	PickTeam        string
	PickKind        string
	WinnerTeam      string
	AlphaCaps       int
	BravoCaps       int
	DurationSeconds int
	EndedAt         int64
	Players         []GatherMapPlayerStat
	Events          []GatherMapEvent
}

type GatherMapPlayerStat struct {
	AccountID        int64
	Username         string
	Team             string
	Kills            int
	Deaths           int
	Assists          int
	DamageDealt      int
	DamageTaken      int
	Captures         int
	FlagGrabs        int
	FlagReturns      int
	FlagDrops        int
	FlagThrows       int
	Headshots        int
	ShotsFired       int
	ShotsHit         int
	CleanCaps        int
	FlagCarrySeconds int
	CarrierKills     int
	CoveringKills    int
	ReturnValue      float64
	Score            float64
}

type GatherMapEvent struct {
	AccountID int64
	Kind      string
	X         float64
	Y         float64
}

// GatherDetailFor returns one completed gather by id.
func (s *Store) GatherDetailFor(ctx context.Context, id int64) (GatherDetail, error) {
	var g GatherDetail
	err := s.db.QueryRowContext(ctx, `
		SELECT id, started_at, COALESCE(ended_at, 0), COALESCE(winner_team, ''),
		       alpha_wins, bravo_wins, drawn_maps, maps_played
		FROM matches WHERE id = ? AND status = 'completed'`, id).
		Scan(&g.ID, &g.StartedAt, &g.EndedAt, &g.Winner, &g.AlphaWins, &g.BravoWins, &g.DrawnMaps, &g.MapsPlayed)
	if errors.Is(err, sql.ErrNoRows) {
		return GatherDetail{}, ErrNotFound
	}
	if err != nil {
		return GatherDetail{}, err
	}
	ratings, err := s.loadRatingTable(ctx)
	if err != nil {
		return GatherDetail{}, err
	}
	matchScores := ratings.matchScoresFor(id)
	mvpAccount, hasMVP := ratings.matchMVPAccount(id)

	prows, err := s.db.QueryContext(ctx, `
		SELECT mp.account_id, COALESCE(a.username, mp.username), mp.team, mp.captain, mp.mmr_before, mp.mmr_after
		FROM match_players mp
		LEFT JOIN accounts a ON a.id = mp.account_id
		WHERE mp.match_id = ? ORDER BY mp.team, COALESCE(a.username, mp.username)`, id)
	if err != nil {
		return GatherDetail{}, err
	}
	for prows.Next() {
		var p GatherDetailPlayer
		var after sql.NullInt64
		if err := prows.Scan(&p.AccountID, &p.Username, &p.Team, &p.Captain, &p.MMRBefore, &after); err != nil {
			prows.Close()
			return GatherDetail{}, err
		}
		if after.Valid {
			v := int(after.Int64)
			p.MMRAfter = &v
		}
		p.Score = matchScores[p.AccountID]
		p.MVP = hasMVP && p.AccountID == mvpAccount
		g.Players = append(g.Players, p)
	}
	if err := prows.Err(); err != nil {
		prows.Close()
		return GatherDetail{}, err
	}
	prows.Close()

	mrows, err := s.db.QueryContext(ctx, `
		SELECT map_number, map_name, pick_team, pick_kind, COALESCE(winner_team, ''),
		       alpha_caps, bravo_caps, duration_seconds, ended_at
		FROM match_maps WHERE match_id = ? ORDER BY map_number`, id)
	if err != nil {
		return GatherDetail{}, err
	}
	for mrows.Next() {
		var m GatherDetailMap
		if err := mrows.Scan(&m.Number, &m.Name, &m.PickTeam, &m.PickKind, &m.WinnerTeam,
			&m.AlphaCaps, &m.BravoCaps, &m.DurationSeconds, &m.EndedAt); err != nil {
			mrows.Close()
			return GatherDetail{}, err
		}
		g.Maps = append(g.Maps, m)
	}
	if err := mrows.Err(); err != nil {
		mrows.Close()
		return GatherDetail{}, err
	}
	mrows.Close()

	for i := range g.Maps {
		m := &g.Maps[i]
		srows, err := s.db.QueryContext(ctx, `
			SELECT pms.account_id, COALESCE(a.username, mp.username, ''), pms.team,
			       pms.kills, pms.deaths, pms.assists, pms.damage_dealt, pms.damage_taken,
			       pms.captures, pms.flag_grabs, pms.flag_returns, pms.flag_drops, pms.flag_throws,
			       pms.headshots, pms.shots_fired, pms.shots_hit,
			       pms.clean_caps, pms.flag_carry_seconds, pms.carrier_kills,
			       pms.covering_kills, pms.return_value
			FROM player_map_stats pms
			LEFT JOIN match_players mp ON mp.match_id = pms.match_id AND mp.account_id = pms.account_id
			LEFT JOIN accounts a ON a.id = pms.account_id
			WHERE pms.match_id = ? AND pms.map_number = ?
			ORDER BY pms.team, pms.kills DESC, COALESCE(a.username, mp.username)`, id, m.Number)
		if err != nil {
			return GatherDetail{}, err
		}
		for srows.Next() {
			var p GatherMapPlayerStat
			if err := srows.Scan(&p.AccountID, &p.Username, &p.Team, &p.Kills, &p.Deaths, &p.Assists,
				&p.DamageDealt, &p.DamageTaken, &p.Captures, &p.FlagGrabs, &p.FlagReturns, &p.FlagDrops,
				&p.FlagThrows, &p.Headshots, &p.ShotsFired, &p.ShotsHit,
				&p.CleanCaps, &p.FlagCarrySeconds, &p.CarrierKills, &p.CoveringKills, &p.ReturnValue); err != nil {
				srows.Close()
				return GatherDetail{}, err
			}
			if score, ok := ratings.roundScore(id, m.Number, p.AccountID); ok {
				p.Score = score.Score
			}
			m.Players = append(m.Players, p)
		}
		if err := srows.Err(); err != nil {
			srows.Close()
			return GatherDetail{}, err
		}
		srows.Close()

		erows, err := s.db.QueryContext(ctx, `
			SELECT account_id, kind, x, y
			FROM match_map_events WHERE match_id = ? AND map_number = ? ORDER BY rowid`, id, m.Number)
		if err != nil {
			return GatherDetail{}, err
		}
		for erows.Next() {
			var e GatherMapEvent
			if err := erows.Scan(&e.AccountID, &e.Kind, &e.X, &e.Y); err != nil {
				erows.Close()
				return GatherDetail{}, err
			}
			m.Events = append(m.Events, e)
		}
		if err := erows.Err(); err != nil {
			erows.Close()
			return GatherDetail{}, err
		}
		erows.Close()
	}
	return g, nil
}

// GatherListEntry is one completed gather in the website's Gathers listing.
type GatherListEntry struct {
	ID         int64
	EndedAt    int64
	Winner     string
	AlphaWins  int
	BravoWins  int
	DrawnMaps  int
	MapsPlayed int
	Maps       []string
	Players    []GatherListPlayer
}

type GatherListPlayer struct {
	Username string
	Team     string
}

type GatherListPage struct {
	Entries []GatherListEntry
	Total   int
	Page    int
	Pages   int
}

// GatherListPage returns one page of completed gathers, newest first.
func (s *Store) GatherListPage(ctx context.Context, page, perPage int) (GatherListPage, error) {
	if perPage <= 0 || perPage > 50 {
		perPage = 25
	}
	if page < 1 {
		page = 1
	}
	var total int
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM matches WHERE status = 'completed'`).Scan(&total); err != nil {
		return GatherListPage{}, err
	}
	pages := (total + perPage - 1) / perPage
	if pages < 1 {
		pages = 1
	}
	if page > pages {
		page = pages
	}
	out := GatherListPage{Total: total, Page: page, Pages: pages}
	rows, err := s.db.QueryContext(ctx, `
		SELECT id, ended_at, COALESCE(winner_team, ''), alpha_wins, bravo_wins, drawn_maps, maps_played
		FROM matches WHERE status = 'completed'
		ORDER BY ended_at DESC, id DESC LIMIT ? OFFSET ?`, perPage, (page-1)*perPage)
	if err != nil {
		return GatherListPage{}, err
	}
	for rows.Next() {
		var g GatherListEntry
		if err := rows.Scan(&g.ID, &g.EndedAt, &g.Winner, &g.AlphaWins, &g.BravoWins, &g.DrawnMaps, &g.MapsPlayed); err != nil {
			rows.Close()
			return GatherListPage{}, err
		}
		out.Entries = append(out.Entries, g)
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return GatherListPage{}, err
	}
	rows.Close()
	for i := range out.Entries {
		g := &out.Entries[i]
		mrows, err := s.db.QueryContext(ctx, `SELECT map_name FROM match_maps WHERE match_id = ? ORDER BY map_number`, g.ID)
		if err != nil {
			return GatherListPage{}, err
		}
		for mrows.Next() {
			var name string
			if err := mrows.Scan(&name); err != nil {
				mrows.Close()
				return GatherListPage{}, err
			}
			g.Maps = append(g.Maps, name)
		}
		if err := mrows.Err(); err != nil {
			mrows.Close()
			return GatherListPage{}, err
		}
		mrows.Close()
		prows, err := s.db.QueryContext(ctx, `
			SELECT COALESCE(a.username, mp.username), mp.team
			FROM match_players mp
			LEFT JOIN accounts a ON a.id = mp.account_id
			WHERE mp.match_id = ?
			ORDER BY CASE mp.team WHEN 'alpha' THEN 0 ELSE 1 END, COALESCE(a.username, mp.username)`, g.ID)
		if err != nil {
			return GatherListPage{}, err
		}
		for prows.Next() {
			var p GatherListPlayer
			if err := prows.Scan(&p.Username, &p.Team); err != nil {
				prows.Close()
				return GatherListPage{}, err
			}
			g.Players = append(g.Players, p)
		}
		if err := prows.Err(); err != nil {
			prows.Close()
			return GatherListPage{}, err
		}
		prows.Close()
	}
	return out, nil
}
