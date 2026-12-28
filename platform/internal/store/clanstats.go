package store

import (
	"context"
	"database/sql"
	"errors"
	"sort"
	"strings"
)

// MemberStats is one player's completed-gather record on the clan and faction stats
// pages. Role and JoinedAt are set on a clan roster and zero in faction lists.
type MemberStats struct {
	AccountID int64
	Username  string
	Private   bool
	Role      string
	JoinedAt  int64
	MMR       int
	Gathers   int
	Wins      int
	Losses    int
	Kills     int
	Deaths    int
	KDRatio   float64
	Captures  int
}

// ClanStats is a clan with aggregate stats over its current members' completed gathers.
// Roster is filled by ClanStatsForTag and left empty by ClanStats.
type ClanStats struct {
	ID          int64
	Name        string
	Tag         string
	Faction     string
	OwnerID     int64
	CreatedAt   int64
	MemberCount int
	AverageMMR  float64
	Gathers     int
	Wins        int
	Losses      int
	Kills       int
	Deaths      int
	KDRatio     float64
	Captures    int
	Roster      []MemberStats
}

// FactionStats is one faction's aggregate record, its clans and its top members by MMR.
type FactionStats struct {
	Faction     string
	MemberCount int
	ClanCount   int
	AverageMMR  float64
	Gathers     int
	Wins        int
	Losses      int
	Kills       int
	Deaths      int
	KDRatio     float64
	Captures    int
	Clans       []ClanStats
	TopMembers  []MemberStats
}

// career is one account's completed-gather record. Gathers counts completed-match
// appearances (a draw counts as an appearance but neither a win nor a loss); kills,
// deaths and captures are summed from player_map_stats over completed matches.
type career struct {
	accountID int64
	username  string
	mmr       int
	faction   string
	gathers   int
	wins      int
	losses    int
	kills     int
	deaths    int
	captures  int
}

// careerSelect is the per-account career query. Only completed matches count; aborted,
// voided and live matches are excluded throughout.
const careerSelect = `
	SELECT a.id, a.username, a.mmr, COALESCE(p.faction, ''),
	       COALESCE((SELECT COUNT(*) FROM match_players mp
	                 JOIN matches m ON m.id = mp.match_id AND m.status = 'completed'
	                 WHERE mp.account_id = a.id), 0),
	       COALESCE((SELECT COUNT(*) FROM match_players mp
	                 JOIN matches m ON m.id = mp.match_id AND m.status = 'completed'
	                 WHERE mp.account_id = a.id AND m.winner_team = mp.team), 0),
	       COALESCE((SELECT COUNT(*) FROM match_players mp
	                 JOIN matches m ON m.id = mp.match_id AND m.status = 'completed'
	                 WHERE mp.account_id = a.id
	                   AND m.winner_team IN ('alpha', 'bravo')
	                   AND m.winner_team <> mp.team), 0),
	       COALESCE((SELECT SUM(pms.kills) FROM player_map_stats pms
	                 JOIN matches m ON m.id = pms.match_id AND m.status = 'completed'
	                 WHERE pms.account_id = a.id), 0),
	       COALESCE((SELECT SUM(pms.deaths) FROM player_map_stats pms
	                 JOIN matches m ON m.id = pms.match_id AND m.status = 'completed'
	                 WHERE pms.account_id = a.id), 0),
	       COALESCE((SELECT SUM(pms.captures) FROM player_map_stats pms
	                 JOIN matches m ON m.id = pms.match_id AND m.status = 'completed'
	                 WHERE pms.account_id = a.id), 0)
	FROM accounts a
	LEFT JOIN account_profiles p ON p.account_id = a.id`

func (s *Store) careerStats(ctx context.Context, where string, args ...any) ([]career, error) {
	query := careerSelect
	if where != "" {
		query += " WHERE " + where
	}
	query += " ORDER BY a.username COLLATE NOCASE"
	rows, err := s.db.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]career, 0)
	for rows.Next() {
		var c career
		if err := rows.Scan(&c.accountID, &c.username, &c.mmr, &c.faction,
			&c.gathers, &c.wins, &c.losses, &c.kills, &c.deaths, &c.captures); err != nil {
			return nil, err
		}
		out = append(out, c)
	}
	return out, rows.Err()
}

func (s *Store) careersForAccounts(ctx context.Context, ids []int64) (map[int64]career, error) {
	out := make(map[int64]career, len(ids))
	if len(ids) == 0 {
		return out, nil
	}
	placeholders := strings.TrimSuffix(strings.Repeat("?,", len(ids)), ",")
	args := make([]any, len(ids))
	for i, id := range ids {
		args[i] = id
	}
	rows, err := s.careerStats(ctx, "a.id IN ("+placeholders+")", args...)
	if err != nil {
		return nil, err
	}
	for _, c := range rows {
		out[c.accountID] = c
	}
	return out, nil
}

// memberFromCareer converts a career to the page-facing member stats.
func memberFromCareer(c career) MemberStats {
	return MemberStats{
		AccountID: c.accountID,
		Username:  c.username,
		MMR:       c.mmr,
		Gathers:   c.gathers,
		Wins:      c.wins,
		Losses:    c.losses,
		Kills:     c.kills,
		Deaths:    c.deaths,
		KDRatio:   ratio(c.kills, c.deaths),
		Captures:  c.captures,
	}
}

func averageMMR(members []MemberStats) float64 {
	if len(members) == 0 {
		return 0
	}
	sum := 0
	for _, m := range members {
		sum += m.MMR
	}
	return float64(sum) / float64(len(members))
}

func aggregateMembers(members []MemberStats) (gathers, wins, losses, kills, deaths, captures int, kd float64) {
	for _, m := range members {
		gathers += m.Gathers
		wins += m.Wins
		losses += m.Losses
		kills += m.Kills
		deaths += m.Deaths
		captures += m.Captures
	}
	return gathers, wins, losses, kills, deaths, captures, ratio(kills, deaths)
}

// clanByTag looks a clan up by tag, case-insensitively.
func (s *Store) clanByTag(ctx context.Context, tag string) (Clan, error) {
	var c Clan
	err := s.db.QueryRowContext(ctx, `
		SELECT c.id, c.name, c.tag, c.faction, c.owner_account_id, c.created_at,
		       (SELECT COUNT(*) FROM clan_members x WHERE x.clan_id = c.id)
		FROM clans c
		WHERE c.tag = ? COLLATE NOCASE`, strings.TrimSpace(tag)).Scan(
		&c.ID, &c.Name, &c.Tag, &c.Faction, &c.OwnerID, &c.CreatedAt, &c.Members)
	if errors.Is(err, sql.ErrNoRows) {
		return Clan{}, ErrNotFound
	}
	return c, err
}

// ClanStats lists every clan with aggregate stats over its current members' completed
// gathers, ordered by name. Roster is left empty; use ClanStatsForTag for a roster.
func (s *Store) ClanStats(ctx context.Context) ([]ClanStats, error) {
	clans, err := s.Clans(ctx)
	if err != nil {
		return nil, err
	}
	rows, err := s.db.QueryContext(ctx, `SELECT clan_id, account_id FROM clan_members`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	members := make(map[int64][]int64)
	var allIDs []int64
	for rows.Next() {
		var clanID, accountID int64
		if err := rows.Scan(&clanID, &accountID); err != nil {
			return nil, err
		}
		members[clanID] = append(members[clanID], accountID)
		allIDs = append(allIDs, accountID)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	careers, err := s.careersForAccounts(ctx, allIDs)
	if err != nil {
		return nil, err
	}
	out := make([]ClanStats, 0, len(clans))
	for _, c := range clans {
		stats := ClanStats{
			ID:          c.ID,
			Name:        c.Name,
			Tag:         c.Tag,
			Faction:     c.Faction,
			OwnerID:     c.OwnerID,
			CreatedAt:   c.CreatedAt,
			MemberCount: len(members[c.ID]),
		}
		list := make([]MemberStats, 0, len(members[c.ID]))
		for _, id := range members[c.ID] {
			if cr, ok := careers[id]; ok {
				list = append(list, memberFromCareer(cr))
			}
		}
		stats.AverageMMR = averageMMR(list)
		stats.Gathers, stats.Wins, stats.Losses, stats.Kills, stats.Deaths, stats.Captures, stats.KDRatio = aggregateMembers(list)
		out = append(out, stats)
	}
	return out, nil
}

// ClanStatsForTag returns one clan's aggregate stats and roster (owner first, then by
// username) with each member's own completed-gather record. Tag lookup is
// case-insensitive; an unknown tag is ErrNotFound.
func (s *Store) ClanStatsForTag(ctx context.Context, tag string) (ClanStats, error) {
	c, err := s.clanByTag(ctx, tag)
	if err != nil {
		return ClanStats{}, err
	}
	roster, err := s.clanRoster(ctx, c.ID)
	if err != nil {
		return ClanStats{}, err
	}
	ids := make([]int64, 0, len(roster))
	for _, m := range roster {
		ids = append(ids, m.AccountID)
	}
	careers, err := s.careersForAccounts(ctx, ids)
	if err != nil {
		return ClanStats{}, err
	}
	members := make([]MemberStats, 0, len(roster))
	for _, m := range roster {
		ms := memberFromCareer(careers[m.AccountID])
		ms.Username = m.Username
		ms.Role = m.Role
		ms.JoinedAt = m.JoinedAt
		members = append(members, ms)
	}
	stats := ClanStats{
		ID:          c.ID,
		Name:        c.Name,
		Tag:         c.Tag,
		Faction:     c.Faction,
		OwnerID:     c.OwnerID,
		CreatedAt:   c.CreatedAt,
		MemberCount: len(members),
		Roster:      members,
	}
	stats.AverageMMR = averageMMR(members)
	stats.Gathers, stats.Wins, stats.Losses, stats.Kills, stats.Deaths, stats.Captures, stats.KDRatio = aggregateMembers(members)
	return stats, nil
}

// FactionStats returns the two factions, Communists then Fascists, with aggregate stats
// over their current members, their clans (alphabetical) and their top five members by
// MMR. Both factions are always present, even when empty.
func (s *Store) FactionStats(ctx context.Context) ([]FactionStats, error) {
	careers, err := s.careerStats(ctx, "")
	if err != nil {
		return nil, err
	}
	clans, err := s.ClanStats(ctx)
	if err != nil {
		return nil, err
	}
	byFaction := make(map[string][]career)
	for _, c := range careers {
		if c.faction == FactionCommunists || c.faction == FactionFascists {
			byFaction[c.faction] = append(byFaction[c.faction], c)
		}
	}
	out := make([]FactionStats, 0, 2)
	for _, faction := range []string{FactionCommunists, FactionFascists} {
		stats := FactionStats{
			Faction: faction,
			Clans:   make([]ClanStats, 0),
		}
		members := make([]MemberStats, 0, len(byFaction[faction]))
		for _, c := range byFaction[faction] {
			members = append(members, memberFromCareer(c))
		}
		stats.MemberCount = len(members)
		stats.AverageMMR = averageMMR(members)
		stats.Gathers, stats.Wins, stats.Losses, stats.Kills, stats.Deaths, stats.Captures, stats.KDRatio = aggregateMembers(members)
		for _, c := range clans {
			if c.Faction == faction {
				stats.Clans = append(stats.Clans, c)
			}
		}
		stats.ClanCount = len(stats.Clans)
		top := make([]MemberStats, len(members))
		copy(top, members)
		sort.SliceStable(top, func(i, j int) bool {
			if top[i].MMR != top[j].MMR {
				return top[i].MMR > top[j].MMR
			}
			return strings.ToLower(top[i].Username) < strings.ToLower(top[j].Username)
		})
		if len(top) > 5 {
			top = top[:5]
		}
		stats.TopMembers = top
		out = append(out, stats)
	}
	return out, nil
}
