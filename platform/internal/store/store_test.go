package store

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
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

func TestDeathmatchStatsLeaderboardAndProfile(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	now := int64(1_800_000_000)
	mustExec := func(sql string, args ...any) {
		t.Helper()
		if _, err := st.DB().ExecContext(ctx, sql, args...); err != nil {
			t.Fatalf("%s: %v", sql, err)
		}
	}
	mustCreate := func(name string) Account {
		t.Helper()
		a, err := st.CreateAccount(ctx, name, "hash", now)
		if err != nil {
			t.Fatal(err)
		}
		return a
	}
	alice := mustCreate("Alice")
	bob := mustCreate("Bob")
	carol := mustCreate("carol")
	dave := mustCreate("dave")
	eve := mustCreate("Eve")
	mustCreate("Frank") // never played a deathmatch

	// The account fields travel with each entry, so a non-default MMR must come through.
	mustExec(`UPDATE accounts SET mmr = 1150, mmr_games = 4 WHERE id = ?`, alice.ID)

	mustExec(`INSERT INTO deathmatch_rounds (id, map_name, started_at, ended_at, duration_seconds, reason)
		VALUES (1, 'Arena', ?, ?, 300, 'time'), (2, 'Jungle', ?, ?, 240, 'gather')`,
		now, now+300, now+900, now+1140)
	// Round 1: Alice 7/3, Bob 5/5, carol 7/1, dave 4/2, Eve 3/2.
	mustExec(`INSERT INTO deathmatch_stats (round_id, account_id, username, kills, deaths, damage_dealt, damage_taken, headshots, shots_fired, shots_hit)
		VALUES
		(1, ?, 'Alice', 7, 3, 800, 300, 3, 20, 10),
		(1, ?, 'Bob', 5, 5, 500, 500, 1, 20, 8),
		(1, ?, 'carol', 7, 1, 700, 200, 2, 18, 9),
		(1, ?, 'dave', 4, 2, 400, 300, 1, 15, 6),
		(1, ?, 'Eve', 3, 2, 300, 250, 0, 12, 4)`,
		alice.ID, bob.ID, carol.ID, dave.ID, eve.ID)
	// Round 2: Alice 5/4, carol 3/5, dave 3/0, Eve 4/0; Bob sits this one out.
	mustExec(`INSERT INTO deathmatch_stats (round_id, account_id, username, kills, deaths, damage_dealt, damage_taken, headshots, shots_fired, shots_hit)
		VALUES
		(2, ?, 'Alice', 5, 4, 600, 500, 2, 20, 10),
		(2, ?, 'carol', 3, 5, 350, 450, 1, 16, 7),
		(2, ?, 'dave', 3, 0, 300, 100, 1, 10, 6),
		(2, ?, 'Eve', 4, 0, 350, 80, 2, 10, 7)`,
		alice.ID, carol.ID, dave.ID, eve.ID)

	// Totals: Alice 12/7 in 2 rounds, carol 10/6, dave 7/2, Eve 7/2, Bob 5/5 in 1.
	// dave and Eve tie on kills and deaths, so the username NOCASE tie-break puts dave
	// first (a binary sort would put "Eve" first). Frank has no rows and is left out.
	entries, err := st.DeathmatchLeaderboard(ctx, 50)
	if err != nil {
		t.Fatal(err)
	}
	wantOrder := []string{"Alice", "carol", "dave", "Eve", "Bob"}
	if len(entries) != len(wantOrder) {
		t.Fatalf("leaderboard entries: %d %+v", len(entries), entries)
	}
	for i, want := range wantOrder {
		if entries[i].Account.Username != want {
			t.Fatalf("entry %d: got %q, want %q (%+v)", i, entries[i].Account.Username, want, entries)
		}
	}
	first := entries[0]
	if first.Account.ID != alice.ID || first.Account.Username != "Alice" || first.Account.MMR != 1150 ||
		first.Account.MMRGames != 4 || first.Account.CreatedAt != now {
		t.Fatalf("account fields: %+v", first.Account)
	}
	if first.Kills != 12 || first.Deaths != 7 || first.Rounds != 2 || first.KDRatio != 12.0/7.0 {
		t.Fatalf("Alice entry: %+v", first)
	}
	daveEntry := entries[2]
	if daveEntry.Account.Username != "dave" || daveEntry.Kills != 7 || daveEntry.Deaths != 2 || daveEntry.Rounds != 2 || daveEntry.KDRatio != 7.0/2.0 {
		t.Fatalf("dave entry: %+v", daveEntry)
	}
	bobEntry := entries[4]
	if bobEntry.Kills != 5 || bobEntry.Deaths != 5 || bobEntry.Rounds != 1 || bobEntry.KDRatio != 1 {
		t.Fatalf("Bob entry: %+v", bobEntry)
	}

	top, err := st.DeathmatchLeaderboard(ctx, 2)
	if err != nil || len(top) != 2 || top[0].Account.Username != "Alice" || top[1].Account.Username != "carol" {
		t.Fatalf("limited leaderboard: %+v %v", top, err)
	}

	profile, err := st.ProfileByID(ctx, alice.ID)
	if err != nil {
		t.Fatal(err)
	}
	dm := profile.Deathmatch
	if dm.Rounds != 2 || dm.Kills != 12 || dm.Deaths != 7 || dm.KDRatio != 12.0/7.0 {
		t.Fatalf("deathmatch profile: %+v", dm)
	}
	if dm.DamageDealt != 1400 || dm.DamageTaken != 800 || dm.DamageRatio != 1.75 ||
		dm.Headshots != 5 || dm.ShotsFired != 40 || dm.ShotsHit != 20 || dm.Accuracy != 0.5 {
		t.Fatalf("deathmatch profile counters: %+v", dm)
	}
	byName, err := st.ProfileByUsername(ctx, "alice")
	if err != nil || byName.Deathmatch != dm {
		t.Fatalf("profile by username: %+v %v", byName.Deathmatch, err)
	}
	frank, err := st.ProfileByUsername(ctx, "frank")
	if err != nil || frank.Deathmatch != (DeathmatchStats{}) {
		t.Fatalf("profile without rounds: %+v %v", frank.Deathmatch, err)
	}
	// The JSON field is what /api/me and the player API serve.
	raw, err := json.Marshal(profile)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(raw), `"deathmatch":{"rounds":2,"kills":12,"deaths":7,`) {
		t.Fatalf("profile JSON missing deathmatch: %s", raw)
	}

	// A board with no deathmatch rows is an empty array, never null.
	emptyStore := openTest(t)
	empty, err := emptyStore.DeathmatchLeaderboard(ctx, 50)
	if err != nil || empty == nil || len(empty) != 0 {
		t.Fatalf("empty leaderboard: %#v %v", empty, err)
	}
	if encoded, err := json.Marshal(empty); err != nil || string(encoded) != "[]" {
		t.Fatalf("empty leaderboard JSON: %s %v", encoded, err)
	}
}

func TestDeathmatchSchemaCascadeAndDefaults(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	now := int64(1_800_000_000)
	alice, err := st.CreateAccount(ctx, "Alice", "hash", now)
	if err != nil {
		t.Fatal(err)
	}
	mustExec := func(sql string, args ...any) {
		t.Helper()
		if _, err := st.DB().ExecContext(ctx, sql, args...); err != nil {
			t.Fatalf("%s: %v", sql, err)
		}
	}
	// The reason check and foreign keys are enforced by the schema.
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO deathmatch_rounds (map_name, started_at, ended_at, reason) VALUES ('Arena', ?, ?, 'bogus')`, now, now+60); err == nil {
		t.Fatal("invalid deathmatch reason was accepted")
	}
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO deathmatch_stats (round_id, account_id, username) VALUES (999, ?, 'Alice')`, alice.ID); err == nil {
		t.Fatal("stats for a missing round were accepted")
	}
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO deathmatch_stats (round_id, account_id, username) VALUES (1, 999, 'Ghost')`); err == nil {
		t.Fatal("stats for a missing account were accepted")
	}

	// Defaults: reason is 'time' and duration is 0 when omitted.
	mustExec(`INSERT INTO deathmatch_rounds (id, map_name, started_at, ended_at) VALUES (1, 'Arena', ?, ?)`, now, now+120)
	var reason string
	var duration int
	if err := st.DB().QueryRowContext(ctx, `SELECT reason, duration_seconds FROM deathmatch_rounds WHERE id = 1`).Scan(&reason, &duration); err != nil {
		t.Fatal(err)
	}
	if reason != "time" || duration != 0 {
		t.Fatalf("round defaults: reason=%q duration=%d", reason, duration)
	}

	mustExec(`INSERT INTO deathmatch_stats (round_id, account_id, username, kills, deaths) VALUES (1, ?, 'Alice', 4, 2)`, alice.ID)
	// Deleting a round takes its stats with it.
	mustExec(`DELETE FROM deathmatch_rounds WHERE id = 1`)
	var count int
	if err := st.DB().QueryRowContext(ctx, `SELECT COUNT(*) FROM deathmatch_stats`).Scan(&count); err != nil {
		t.Fatal(err)
	}
	if count != 0 {
		t.Fatalf("stats rows left after round delete: %d", count)
	}
	dm, err := st.DeathmatchStatsFor(ctx, alice.ID)
	if err != nil || dm != (DeathmatchStats{}) {
		t.Fatalf("deathmatch totals after cascade: %+v %v", dm, err)
	}
}

func TestSchemaUpgradesExistingDatabase(t *testing.T) {
	path := filepath.Join(t.TempDir(), "gather.db")
	ctx := context.Background()
	now := int64(1_800_000_000)
	st, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	alice, err := st.CreateAccount(ctx, "Alice", "hash", now)
	if err != nil {
		t.Fatal(err)
	}
	bob, err := st.CreateAccount(ctx, "Bob", "hash", now)
	if err != nil {
		t.Fatal(err)
	}
	// Simulate a database created before deathmatch, honours and the social layer existed.
	for _, stmt := range []string{
		`DROP TABLE ssm_matches`, `DROP TABLE ssm_ratings`,
		`DROP TABLE social_messages`,
		`DROP TABLE friend_requests`, `DROP TABLE friends`, `DROP TABLE clan_members`, `DROP TABLE clans`,
		`DROP TABLE account_avatars`, `DROP TABLE account_profiles`,
		`DROP TABLE gather_honours`, `DROP TABLE deathmatch_stats`, `DROP TABLE deathmatch_rounds`,
	} {
		if _, err := st.DB().ExecContext(ctx, stmt); err != nil {
			t.Fatalf("%s: %v", stmt, err)
		}
	}
	if err := st.Close(); err != nil {
		t.Fatal(err)
	}

	// Opening the same file creates the new tables and keeps the old rows.
	st, err = Open(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	kept, err := st.AccountByID(ctx, alice.ID)
	if err != nil || kept.Username != "Alice" {
		t.Fatalf("account after upgrade: %+v %v", kept, err)
	}
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO deathmatch_rounds (id, map_name, started_at, ended_at, reason) VALUES (1, 'Arena', ?, ?, 'time')`, now, now+60); err != nil {
		t.Fatalf("insert round after upgrade: %v", err)
	}
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO deathmatch_stats (round_id, account_id, username, kills, deaths) VALUES (1, ?, 'Alice', 3, 1)`, alice.ID); err != nil {
		t.Fatalf("insert stats after upgrade: %v", err)
	}
	dm, err := st.DeathmatchStatsFor(ctx, alice.ID)
	if err != nil || dm.Rounds != 1 || dm.Kills != 3 || dm.Deaths != 1 || dm.KDRatio != 3 {
		t.Fatalf("deathmatch totals after upgrade: %+v %v", dm, err)
	}
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO matches (id, started_at, ended_at, status) VALUES (1, ?, ?, 'completed')`, now, now+1800); err != nil {
		t.Fatalf("insert match after upgrade: %v", err)
	}
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO gather_honours (match_id, voter_account_id, target_account_id, kind, created_at) VALUES (1, ?, ?, 'honour', ?)`, bob.ID, alice.ID, now+1810); err != nil {
		t.Fatalf("insert honour after upgrade: %v", err)
	}
	upgraded, err := st.AccountByID(ctx, alice.ID)
	if err != nil || upgraded.Honour != 1 || upgraded.Dishonour != 0 || upgraded.HonourScore != 1 {
		t.Fatalf("honour totals after upgrade: %+v %v", upgraded, err)
	}
	// The social tables are recreated too: profile, avatar, clan and friends work on the
	// upgraded file without touching the rows that were already there.
	if err := st.SaveProfile(ctx, alice.ID, FactionCommunists, "she/her", "gathers", now+100); err != nil {
		t.Fatalf("profile after upgrade: %v", err)
	}
	if err := st.SaveProfile(ctx, bob.ID, FactionCommunists, "", "", now+100); err != nil {
		t.Fatalf("second profile after upgrade: %v", err)
	}
	if err := st.SetAvatar(ctx, alice.ID, testAvatarPNG(t), now+101); err != nil {
		t.Fatalf("avatar after upgrade: %v", err)
	}
	details, err := st.ProfileDetailsFor(ctx, alice.ID)
	if err != nil || details.Faction != FactionCommunists || details.Gender != "she/her" ||
		details.Hobbies != "gathers" || details.AvatarURL != "/avatars/Alice?v=1800000101" {
		t.Fatalf("profile details after upgrade: %+v %v", details, err)
	}
	if _, err := st.CreateClan(ctx, alice.ID, "Red Star", "RS", now+102); err != nil {
		t.Fatalf("clan after upgrade: %v", err)
	}
	if _, err := st.JoinClan(ctx, bob.ID, "RS", now+103); err != nil {
		t.Fatalf("join after upgrade: %v", err)
	}
	if out, err := st.SendFriendRequest(ctx, bob.ID, alice.ID, now+104); err != nil || out != FriendRequestSent {
		t.Fatalf("friend request after upgrade: %v %v", out, err)
	}
	if err := st.AcceptFriendRequest(ctx, alice.ID, bob.ID, now+105); err != nil {
		t.Fatalf("accept after upgrade: %v", err)
	}
	friends, err := st.Friends(ctx, alice.ID)
	if err != nil || len(friends) != 1 || friends[0].Username != "Bob" {
		t.Fatalf("friends after upgrade: %+v %v", friends, err)
	}
	clan, err := st.ClanForAccount(ctx, alice.ID)
	if err != nil || clan == nil || clan.Name != "Red Star" || clan.Members != 2 {
		t.Fatalf("clan after upgrade: %+v %v", clan, err)
	}
	// The unified social chat table is created too and accepts messages after the upgrade.
	if _, err := st.SendSocialChat(ctx, alice.ID, "faction", "hello after upgrade", "", now+106); err != nil {
		t.Fatalf("chat after upgrade: %v", err)
	}
	chat, err := st.SocialChatMessages(ctx, alice.ID, 0, 10)
	if err != nil || len(chat) != 1 || chat[0].Text != "hello after upgrade" ||
		chat[0].Channel != "faction" || chat[0].Faction != FactionCommunists || chat[0].Sender != "Alice" {
		t.Fatalf("chat after upgrade: %+v %v", chat, err)
	}
	// SSM ratings and matches work after the upgrade too: upsert both rating rows and
	// insert one completed match in a transaction, then read the board and profile.
	tx, err := st.DB().BeginTx(ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	for _, r := range []struct {
		id     int64
		mmr    int
		wins   int
		losses int
	}{
		{alice.ID, 1016, 1, 0},
		{bob.ID, 984, 0, 1},
	} {
		if _, err := tx.ExecContext(ctx, `
			INSERT INTO ssm_ratings (account_id, mmr, games, wins, losses, updated_at) VALUES (?, ?, 1, ?, ?, ?)
			ON CONFLICT(account_id) DO UPDATE SET
				mmr = excluded.mmr, games = excluded.games,
				wins = excluded.wins, losses = excluded.losses, updated_at = excluded.updated_at`,
			r.id, r.mmr, r.wins, r.losses, now+200); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO ssm_matches (winner_account_id, loser_account_id, winner_fighter, loser_fighter,
			winner_mmr_before, winner_mmr_after, loser_mmr_before, loser_mmr_after, winner_rounds, loser_rounds, ended_at)
		VALUES (?, ?, 'Ryu', 'Ken', 1000, 1016, 1000, 984, 2, 1, ?)`, alice.ID, bob.ID, now+200); err != nil {
		t.Fatal(err)
	}
	if err := tx.Commit(); err != nil {
		t.Fatal(err)
	}
	ssmBoard, err := st.SSMLeaderboard(ctx, 50)
	if err != nil || len(ssmBoard) != 2 || ssmBoard[0].Account.Username != "Alice" || ssmBoard[0].MMR != 1016 ||
		ssmBoard[0].WinRate != 1 || ssmBoard[1].Account.Username != "Bob" || ssmBoard[1].MMR != 984 || ssmBoard[1].WinRate != 0 {
		t.Fatalf("SSM board after upgrade: %+v %v", ssmBoard, err)
	}
	ssmProfile, err := st.ProfileByID(ctx, alice.ID)
	if err != nil || ssmProfile.SSM.MMR != 1016 || ssmProfile.SSM.Rounds != 1 || ssmProfile.SSM.Wins != 1 || ssmProfile.SSM.WinRate != 1 {
		t.Fatalf("SSM profile after upgrade: %+v %v", ssmProfile.SSM, err)
	}
}

func TestOdinSchemaCopyMatchesSQL(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "apps", "server", "gather_schema.odin"))
	if err != nil {
		t.Fatalf("read Odin schema copy: %v", err)
	}
	text := string(raw)
	start := strings.Index(text, "`")
	end := strings.LastIndex(text, "`")
	if start < 0 || end <= start {
		t.Fatal("Odin schema copy has no backtick SQL string")
	}
	odinSchema := text[start+1 : end]
	want := normalizeSchema(schema)
	got := normalizeSchema(odinSchema)
	if got != want {
		t.Fatal("apps/server/gather_schema.odin is out of step with platform/internal/store/schema.sql")
	}
	for _, table := range []string{
		"deathmatch_rounds", "deathmatch_stats", "gather_weapon_stats", "deathmatch_weapon_stats", "gather_honours",
		"gather_workers", "gather_assignments",
		"account_profiles", "account_avatars", "clans", "clan_members", "friends", "friend_requests",
		"social_messages", "ssm_ratings", "ssm_matches", "match_map_events", "clips", "clip_reports", "news",
	} {
		if !strings.Contains(got, "CREATE TABLE IF NOT EXISTS "+table+" (") {
			t.Fatalf("Odin schema copy is missing table %s", table)
		}
	}
	// The DM, honour and social tables must be present with their indexes in the Go schema too.
	for _, want := range []string{
		"CREATE TABLE IF NOT EXISTS deathmatch_rounds (",
		"CREATE TABLE IF NOT EXISTS deathmatch_stats (",
		"CREATE TABLE IF NOT EXISTS gather_workers (",
		"CREATE TABLE IF NOT EXISTS gather_assignments (",
		"CREATE INDEX IF NOT EXISTS deathmatch_rounds_ended ON deathmatch_rounds(ended_at DESC);",
		"CREATE INDEX IF NOT EXISTS deathmatch_stats_account ON deathmatch_stats(account_id);",
		"CREATE TABLE IF NOT EXISTS gather_honours (",
		"CREATE INDEX IF NOT EXISTS gather_honours_target ON gather_honours(target_account_id, kind);",
		"CREATE TABLE IF NOT EXISTS account_profiles (",
		"CREATE TABLE IF NOT EXISTS account_avatars (",
		"CREATE TABLE IF NOT EXISTS clans (",
		"CREATE TABLE IF NOT EXISTS clan_members (",
		"CREATE INDEX IF NOT EXISTS clan_members_clan ON clan_members(clan_id);",
		"CREATE TABLE IF NOT EXISTS friends (",
		"CREATE TABLE IF NOT EXISTS friend_requests (",
		"CREATE INDEX IF NOT EXISTS friend_requests_to ON friend_requests(to_account_id);",
		"CREATE TABLE IF NOT EXISTS social_messages (",
		"CREATE INDEX IF NOT EXISTS social_messages_faction ON social_messages(faction, id);",
		"CREATE INDEX IF NOT EXISTS social_messages_clan ON social_messages(clan_id, id);",
		"CREATE INDEX IF NOT EXISTS social_messages_target ON social_messages(target_account_id, id);",
		"CREATE INDEX IF NOT EXISTS social_messages_sender ON social_messages(sender_account_id, id);",
		"CREATE TABLE IF NOT EXISTS match_map_events (",
		"CREATE INDEX IF NOT EXISTS match_map_events_map ON match_map_events(match_id, map_number);",
		"CREATE TABLE IF NOT EXISTS ssm_ratings (",
		"CREATE TABLE IF NOT EXISTS ssm_matches (",
		"CREATE INDEX IF NOT EXISTS ssm_matches_ended ON ssm_matches(ended_at DESC);",
		"CREATE INDEX IF NOT EXISTS ssm_matches_winner ON ssm_matches(winner_account_id, id);",
		"CREATE INDEX IF NOT EXISTS ssm_matches_loser ON ssm_matches(loser_account_id, id);",
		"CREATE INDEX IF NOT EXISTS ssm_ratings_mmr ON ssm_ratings(mmr DESC, wins DESC);",
		"CREATE TABLE IF NOT EXISTS clips (",
		"CREATE INDEX IF NOT EXISTS clips_created ON clips(created_at DESC);",
		"CREATE INDEX IF NOT EXISTS clips_account ON clips(account_id);",
		"CREATE TABLE IF NOT EXISTS clip_reports (",
	} {
		if !containsSchemaLine(want) {
			t.Fatalf("schema.sql is missing %q", want)
		}
	}
	// The clips table keeps the original uploaded MJPEG AVI (source) and game-audio WAV
	// beside the transcoded video, in both copies of the schema.
	for _, col := range []string{
		"\tsource           BLOB,",
		"\tgame_audio       BLOB,",
		"\tprivacy_level TEXT NOT NULL DEFAULT 'public' CHECK (privacy_level IN ('public', 'friends', 'private')),",
	} {
		if !containsSchemaLine(col) {
			t.Fatalf("schema.sql is missing column %q", col)
		}
	}
}

// containsSchemaLine reports whether want is a line of the normalized Go schema.
func containsSchemaLine(want string) bool {
	for _, line := range strings.Split(normalizeSchema(schema), "\n") {
		if line == want {
			return true
		}
	}
	return false
}

// normalizeSchema removes SQL line comments, trailing whitespace and blank lines so the
// comment-free Odin copy can be compared with schema.sql.
func normalizeSchema(sqlText string) string {
	var lines []string
	for _, line := range strings.Split(sqlText, "\n") {
		if i := strings.Index(line, "--"); i >= 0 {
			line = line[:i]
		}
		line = strings.TrimRight(line, " \t\r")
		if strings.TrimSpace(line) == "" {
			continue
		}
		lines = append(lines, line)
	}
	return strings.Join(lines, "\n")
}

func TestHonourTotalsOnAccountQueries(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	now := int64(1_800_000_000)
	mustExec := func(sql string, args ...any) {
		t.Helper()
		if _, err := st.DB().ExecContext(ctx, sql, args...); err != nil {
			t.Fatalf("%s: %v", sql, err)
		}
	}
	mustCreate := func(name string) Account {
		t.Helper()
		a, err := st.CreateAccount(ctx, name, "hash", now)
		if err != nil {
			t.Fatal(err)
		}
		return a
	}
	alice := mustCreate("Alice")
	bob := mustCreate("Bob")
	carol := mustCreate("Carol")
	dave := mustCreate("Dave")
	eve := mustCreate("Eve")
	if alice.Honour != 0 || alice.Dishonour != 0 || alice.HonourScore != 0 {
		t.Fatalf("new account honour: %+v", alice)
	}
	// Bob tops the ladder on MMR even though he has the worst honour score, so the
	// tests below prove honour does not disturb the gather ordering.
	mustExec(`UPDATE accounts SET mmr = 1250 WHERE id = ?`, bob.ID)

	// Votes hang off completed gathers. A voter may cast one honour and one dishonour
	// per gather, so Alice and Carol each cast both kinds in match 1.
	mustExec(`INSERT INTO matches (id, started_at, ended_at, status, maps_played, winner_team) VALUES
		(1, ?, ?, 'completed', 2, 'alpha'), (2, ?, ?, 'completed', 2, 'bravo')`,
		now, now+1800, now+3600, now+5400)
	mustExec(`INSERT INTO gather_honours (match_id, voter_account_id, target_account_id, kind, created_at) VALUES
		(1, ?, ?, 'honour', ?),
		(1, ?, ?, 'honour', ?),
		(1, ?, ?, 'honour', ?),
		(1, ?, ?, 'dishonour', ?),
		(1, ?, ?, 'dishonour', ?),
		(1, ?, ?, 'dishonour', ?),
		(2, ?, ?, 'honour', ?),
		(2, ?, ?, 'honour', ?),
		(2, ?, ?, 'dishonour', ?),
		(2, ?, ?, 'honour', ?)`,
		bob.ID, alice.ID, now,
		carol.ID, alice.ID, now,
		alice.ID, carol.ID, now,
		dave.ID, alice.ID, now,
		alice.ID, bob.ID, now,
		carol.ID, bob.ID, now,
		bob.ID, alice.ID, now,
		dave.ID, bob.ID, now,
		carol.ID, bob.ID, now,
		alice.ID, dave.ID, now)

	// Alice 3/1 (+2), Bob 1/3 (-2), Carol 1/0 (+1), Dave 1/0 (+1), Eve 0/0 (0).
	type wantHonour struct{ honour, dishonour, score int }
	want := map[string]wantHonour{
		"Alice": {3, 1, 2},
		"Bob":   {1, 3, -2},
		"Carol": {1, 0, 1},
		"Dave":  {1, 0, 1},
		"Eve":   {0, 0, 0},
	}
	check := func(where string, a Account) {
		t.Helper()
		w := want[a.Username]
		if a.Honour != w.honour || a.Dishonour != w.dishonour || a.HonourScore != w.score {
			t.Fatalf("%s honour totals for %s: got %d/%d/%d, want %d/%d/%d",
				where, a.Username, a.Honour, a.Dishonour, a.HonourScore, w.honour, w.dishonour, w.score)
		}
	}

	for _, a := range []Account{alice, bob, carol, dave, eve} {
		got, err := st.AccountByID(ctx, a.ID)
		if err != nil {
			t.Fatal(err)
		}
		check("AccountByID", got)
	}
	got, err := st.AccountByUsername(ctx, "aLiCe")
	if err != nil {
		t.Fatal(err)
	}
	check("AccountByUsername", got)

	// The ladder is still ordered by MMR, with honour totals filled in for every row.
	board, err := st.Leaderboard(ctx, 10)
	if err != nil {
		t.Fatal(err)
	}
	if len(board) != 5 {
		t.Fatalf("leaderboard accounts: %d", len(board))
	}
	if board[0].Username != "Bob" || board[1].Username != "Alice" {
		t.Fatalf("leaderboard order: %+v", board)
	}
	for _, a := range board {
		check("Leaderboard", a)
	}

	// SessionAccount feeds the account used by the site header and /api/me.
	tokenHash := []byte("01234567890123456789012345678901")
	if err := st.CreateSession(ctx, alice.ID, tokenHash, now, now+600, "test"); err != nil {
		t.Fatal(err)
	}
	session, err := st.SessionAccount(ctx, tokenHash, now+1)
	if err != nil {
		t.Fatal(err)
	}
	check("SessionAccount", session)

	// Profiles carry the account, so /api/me, /api/players and the player page do too.
	profile, err := st.ProfileByID(ctx, bob.ID)
	if err != nil {
		t.Fatal(err)
	}
	check("ProfileByID", profile.Account)
	profile, err = st.ProfileByUsername(ctx, "bob")
	if err != nil {
		t.Fatal(err)
	}
	check("ProfileByUsername", profile.Account)

	// Deathmatch leaderboard entries include the account fields, honours included.
	mustExec(`INSERT INTO deathmatch_rounds (id, map_name, started_at, ended_at, reason) VALUES (1, 'Arena', ?, ?, 'time')`, now, now+300)
	mustExec(`INSERT INTO deathmatch_stats (round_id, account_id, username, kills, deaths) VALUES (1, ?, 'Alice', 5, 1), (1, ?, 'Bob', 2, 4)`, alice.ID, bob.ID)
	dm, err := st.DeathmatchLeaderboard(ctx, 10)
	if err != nil {
		t.Fatal(err)
	}
	if len(dm) != 2 {
		t.Fatalf("deathmatch leaderboard: %+v", dm)
	}
	check("DeathmatchLeaderboard", dm[0].Account)
	check("DeathmatchLeaderboard", dm[1].Account)

	// The JSON contract the APIs expose.
	raw, err := json.Marshal(dm[0].Account)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(raw), `"honour":3,"dishonour":1,"honour_score":2`) {
		t.Fatalf("account JSON missing honour fields: %s", raw)
	}
}

func TestGatherHonoursSchemaConstraints(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	now := int64(1_800_000_000)
	alice, err := st.CreateAccount(ctx, "Alice", "hash", now)
	if err != nil {
		t.Fatal(err)
	}
	bob, err := st.CreateAccount(ctx, "Bob", "hash", now)
	if err != nil {
		t.Fatal(err)
	}
	mustExec := func(sql string, args ...any) {
		t.Helper()
		if _, err := st.DB().ExecContext(ctx, sql, args...); err != nil {
			t.Fatalf("%s: %v", sql, err)
		}
	}
	mustExec(`INSERT INTO matches (id, started_at, ended_at, status) VALUES (1, ?, ?, 'completed')`, now, now+1800)

	// kind only accepts honour and dishonour.
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO gather_honours (match_id, voter_account_id, target_account_id, kind, created_at) VALUES (1, ?, ?, 'bogus', ?)`, bob.ID, alice.ID, now); err == nil {
		t.Fatal("invalid honour kind was accepted")
	}
	// One honour per voter per match: the primary key rejects a second one ...
	mustExec(`INSERT INTO gather_honours (match_id, voter_account_id, target_account_id, kind, created_at) VALUES (1, ?, ?, 'honour', ?)`, bob.ID, alice.ID, now)
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO gather_honours (match_id, voter_account_id, target_account_id, kind, created_at) VALUES (1, ?, ?, 'honour', ?)`, bob.ID, bob.ID, now); err == nil {
		t.Fatal("a second honour from the same voter in the same match was accepted")
	}
	// ... while the same voter can still cast one dishonour in that match.
	mustExec(`INSERT INTO gather_honours (match_id, voter_account_id, target_account_id, kind, created_at) VALUES (1, ?, ?, 'dishonour', ?)`, bob.ID, alice.ID, now)
	// Missing matches and accounts are refused by the foreign keys.
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO gather_honours (match_id, voter_account_id, target_account_id, kind, created_at) VALUES (99, ?, ?, 'honour', ?)`, bob.ID, alice.ID, now); err == nil {
		t.Fatal("honour for a missing match was accepted")
	}
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO gather_honours (match_id, voter_account_id, target_account_id, kind, created_at) VALUES (1, ?, 999, 'honour', ?)`, bob.ID, now); err == nil {
		t.Fatal("honour for a missing target was accepted")
	}
	// Deleting the gather removes its votes and zeroes the totals.
	mustExec(`DELETE FROM matches WHERE id = 1`)
	var count int
	if err := st.DB().QueryRowContext(ctx, `SELECT COUNT(*) FROM gather_honours`).Scan(&count); err != nil {
		t.Fatal(err)
	}
	if count != 0 {
		t.Fatalf("honour rows left after match delete: %d", count)
	}
	after, err := st.AccountByID(ctx, alice.ID)
	if err != nil || after.Honour != 0 || after.Dishonour != 0 || after.HonourScore != 0 {
		t.Fatalf("totals after cascade: %+v %v", after, err)
	}
}
