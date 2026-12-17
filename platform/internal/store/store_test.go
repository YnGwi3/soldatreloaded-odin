package store

import (
	"context"
	"errors"
	"path/filepath"
	"testing"
	"time"
)

func openTest(t *testing.T) *Store {
	t.Helper()
	st, err := Open(filepath.Join(t.TempDir(), "gather.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	return st
}

func TestAccountSessionsAndUsernames(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	now := time.Now().Unix()
	a, err := st.CreateAccount(ctx, "Rattle", "hash", now)
	if err != nil {
		t.Fatal(err)
	}
	if a.MMR != 1000 || a.Username != "Rattle" {
		t.Fatalf("unexpected new account: %+v", a)
	}
	if _, err := st.CreateAccount(ctx, "rattle", "hash", now); !errors.Is(err, ErrUsernameTaken) {
		t.Fatalf("case-insensitive duplicate: got %v", err)
	}
	b, err := st.AccountByUsername(ctx, "RATTLE")
	if err != nil || b.ID != a.ID {
		t.Fatalf("lookup by any case: %+v %v", b, err)
	}
	hash := []byte("01234567890123456789012345678901")
	if err := st.CreateSession(ctx, a.ID, hash, now, now+60, "test"); err != nil {
		t.Fatal(err)
	}
	got, err := st.SessionAccount(ctx, hash, now+1)
	if err != nil || got.ID != a.ID {
		t.Fatalf("session lookup: %+v %v", got, err)
	}
	if _, err := st.SessionAccount(ctx, hash, now+61); !errors.Is(err, ErrSessionGone) {
		t.Fatalf("expired session: %v", err)
	}
	if _, err := st.SessionAccount(ctx, hash, now+62); !errors.Is(err, ErrSessionGone) {
		t.Fatalf("expired session was not purged: %v", err)
	}
}

func TestStatsOnlyCountCompletedMatches(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	now := int64(1_800_000_000)
	alice, _ := st.CreateAccount(ctx, "Alice", "hash", now)
	bob, _ := st.CreateAccount(ctx, "Bob", "hash", now)

	mustExec := func(sql string, args ...any) {
		t.Helper()
		if _, err := st.DB().ExecContext(ctx, sql, args...); err != nil {
			t.Fatalf("%s: %v", sql, err)
		}
	}
	// A completed gather: one map each for Alpha and Bravo and a drawn third.
	mustExec(`INSERT INTO matches (id, started_at, ended_at, status, alpha_wins, bravo_wins, drawn_maps, maps_played, winner_team, map1, map2, map3, pick1_team, pick2_team, map3_kind)
		VALUES (1, ?, ?, 'completed', 1, 1, 1, 3, 'draw', 'ctf_Guardian', 'ctf_Blade', 'ctf_Flash', 'alpha', 'bravo', 'decider')`, now, now+1800)
	mustExec(`INSERT INTO match_players (match_id, account_id, username, team, captain, mmr_before, mmr_after) VALUES (1, ?, 'Alice', 'alpha', 1, 1000, 1012), (1, ?, 'Bob', 'bravo', 0, 1000, 988)`, alice.ID, bob.ID)
	mustExec(`INSERT INTO match_maps (match_id, map_number, map_name, pick_team, pick_kind, winner_team, alpha_caps, bravo_caps, duration_seconds, ended_at)
		VALUES (1, 1, 'ctf_Guardian', 'alpha', 'pick', 'alpha', 10, 4, 500, ?), (1, 2, 'ctf_Blade', 'bravo', 'pick', 'bravo', 6, 10, 600, ?), (1, 3, 'ctf_Flash', 'random', 'decider', 'draw', 5, 5, 600, ?)`, now+500, now+1100, now+1700)
	mustExec(`INSERT INTO player_map_stats (match_id, map_number, account_id, team, kills, deaths, damage_dealt, damage_taken, captures, flag_grabs, flag_returns, flag_drops, flag_throws, headshots, shots_fired, shots_hit)
		VALUES
		(1, 1, ?, 'alpha', 5, 2, 400, 200, 2, 3, 1, 1, 2, 1, 10, 5),
		(1, 2, ?, 'alpha', 3, 4, 250, 350, 0, 1, 0, 0, 1, 0, 12, 6),
		(1, 3, ?, 'alpha', 1, 1, 100, 100, 0, 0, 1, 0, 0, 0, 4, 2)`, alice.ID, alice.ID, alice.ID)
	// An aborted gather must not count toward anything.
	mustExec(`INSERT INTO matches (id, started_at, ended_at, status, winner_team) VALUES (2, ?, ?, 'aborted', NULL)`, now+2000, now+2100)
	mustExec(`INSERT INTO match_players (match_id, account_id, username, team, captain, mmr_before) VALUES (2, ?, 'Alice', 'alpha', 1, 1012)`, alice.ID)
	// A live gather must not count either.
	mustExec(`INSERT INTO matches (id, started_at, status) VALUES (3, ?, 'live')`, now+3000)

	stt, err := st.StatsFor(ctx, alice.ID)
	if err != nil {
		t.Fatal(err)
	}
	if stt.Matches != 1 || stt.MatchWins != 0 || stt.MatchDraws != 1 || stt.MatchLosses != 0 {
		t.Fatalf("match record: %+v", stt)
	}
	if stt.MapsPlayed != 3 || stt.MapWins != 1 || stt.MapLosses != 1 || stt.MapDraws != 1 {
		t.Fatalf("map record: %+v", stt)
	}
	if stt.Kills != 9 || stt.Deaths != 7 || stt.DamageDealt != 750 || stt.DamageTaken != 650 {
		t.Fatalf("totals: %+v", stt)
	}
	if stt.Captures != 2 || stt.FlagGrabs != 4 || stt.FlagReturns != 2 || stt.FlagDrops != 1 {
		t.Fatalf("flag totals: %+v", stt)
	}
	if stt.KDRatio != 9.0/7.0 || stt.DamageRatio != 750.0/650.0 || stt.CapsPerMap != 2.0/3.0 || stt.WinRate != 0 {
		t.Fatalf("ratios: %+v", stt)
	}
	profile, err := st.ProfileByID(ctx, alice.ID)
	if err != nil {
		t.Fatal(err)
	}
	if len(profile.Recent) != 1 || len(profile.Recent[0].Maps) != 3 {
		t.Fatalf("recent: %+v", profile.Recent)
	}
	if profile.Recent[0].Maps[0].Name != "ctf_Guardian" || profile.Recent[0].Maps[0].Kills != 5 {
		t.Fatalf("recent map: %+v", profile.Recent[0].Maps[0])
	}
	overview, err := st.Overview(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if overview.Players != 2 || overview.Matches != 1 || overview.MapsPlayed != 3 || overview.Captures != 2 {
		t.Fatalf("overview: %+v", overview)
	}
	recent, err := st.RecentGathers(ctx, 5)
	if err != nil || len(recent) != 1 || len(recent[0].Maps) != 3 || recent[0].Winner != "draw" {
		t.Fatalf("gathers: %+v %v", recent, err)
	}
}
