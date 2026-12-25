package store

import (
	"context"
	"database/sql"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

// resetToolPaths finds the host reset script and a Python 3 to run it with. The reset is
// a host tool (the droplet host has python3; the containers do not), so the test runs
// the real script rather than a Go copy of it.
func resetToolPaths(t *testing.T) (python, script string) {
	t.Helper()
	script = filepath.Join("..", "..", "..", "scripts", "reset-gather-stats.py")
	if _, err := os.Stat(script); err != nil {
		t.Fatalf("reset tool script %s: %v", script, err)
	}
	for _, name := range []string{"python3", "python"} {
		if p, err := exec.LookPath(name); err == nil {
			return p, script
		}
	}
	t.Skip("python3/python not found; skipping the host reset tool test")
	return "", ""
}

func runResetTool(t *testing.T, python, script string, args ...string) (string, int) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 90*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, python, append([]string{script}, args...)...)
	out, err := cmd.CombinedOutput()
	code := 0
	if err != nil {
		exit, ok := err.(*exec.ExitError)
		if !ok {
			t.Fatalf("run reset tool: %v: %s", err, out)
		}
		code = exit.ExitCode()
	}
	// The tool prints with the platform's line endings; the assertions compare the
	// canonical text on every OS (Windows output is CRLF).
	return strings.ReplaceAll(string(out), "\r\n", "\n"), code
}

func resetRowCount(t *testing.T, db *sql.DB, table string) int64 {
	t.Helper()
	var n int64
	if err := db.QueryRow("SELECT COUNT(*) FROM " + table).Scan(&n); err != nil {
		t.Fatalf("count %s: %v", table, err)
	}
	return n
}

// capturePreservedRows serialises every row the reset must not change: the identity
// columns of accounts, all preserved tables, and the kept AUTOINCREMENT counters.
func capturePreservedRows(t *testing.T, db *sql.DB) []string {
	t.Helper()
	var out []string
	appendQuery := func(label, query string) {
		t.Helper()
		rows, err := db.Query(query)
		if err != nil {
			t.Fatalf("%s: %v", label, err)
		}
		defer rows.Close()
		cols, err := rows.Columns()
		if err != nil {
			t.Fatal(err)
		}
		for rows.Next() {
			vals := make([]any, len(cols))
			ptrs := make([]any, len(cols))
			for i := range vals {
				ptrs[i] = &vals[i]
			}
			if err := rows.Scan(ptrs...); err != nil {
				t.Fatal(err)
			}
			parts := make([]string, len(vals))
			for i, v := range vals {
				if b, ok := v.([]byte); ok {
					parts[i] = fmt.Sprintf("0x%x", b)
				} else {
					parts[i] = fmt.Sprintf("%v", v)
				}
			}
			out = append(out, label+"|"+strings.Join(parts, "|"))
		}
		if err := rows.Err(); err != nil {
			t.Fatal(err)
		}
	}
	appendQuery("accounts", `SELECT id, username, password_hash, created_at, last_seen_at FROM accounts ORDER BY id`)
	appendQuery("sessions", `SELECT token_hash, account_id, created_at, expires_at, user_agent FROM sessions ORDER BY token_hash`)
	appendQuery("account_profiles", `SELECT account_id, faction, gender, hobbies, privacy_level, updated_at FROM account_profiles ORDER BY account_id`)
	appendQuery("account_avatars", `SELECT account_id, mime, data, updated_at FROM account_avatars ORDER BY account_id`)
	appendQuery("clans", `SELECT id, name, tag, owner_account_id, faction, created_at FROM clans ORDER BY id`)
	appendQuery("clan_members", `SELECT clan_id, account_id, role, joined_at FROM clan_members ORDER BY clan_id, account_id`)
	appendQuery("friends", `SELECT account_id, friend_account_id, created_at FROM friends ORDER BY account_id, friend_account_id`)
	appendQuery("friend_requests", `SELECT from_account_id, to_account_id, created_at FROM friend_requests ORDER BY from_account_id, to_account_id`)
	appendQuery("social_messages", `SELECT id, channel, faction, clan_id, sender_account_id, target_account_id, text, created_at FROM social_messages ORDER BY id`)
	appendQuery("sqlite_sequence", `SELECT name, seq FROM sqlite_sequence WHERE name IN ('accounts', 'clans', 'social_messages') ORDER BY name`)
	return out
}

// seedResetScenario builds a database with real gather history, deathmatch rounds,
// honours, SSM data and social/community data, then checks the reset both through SQL
// and through the store's read APIs.
func seedResetScenario(t *testing.T, st *Store) (alice, bob, carol Account, clan Clan, aliceSession []byte, now int64) {
	t.Helper()
	ctx := context.Background()
	now = int64(1_800_000_000)
	var err error
	if alice, err = st.CreateAccount(ctx, "Alice", "hash-alice", now); err != nil {
		t.Fatal(err)
	}
	if bob, err = st.CreateAccount(ctx, "Bob", "hash-bob", now+1); err != nil {
		t.Fatal(err)
	}
	if carol, err = st.CreateAccount(ctx, "Carol", "hash-carol", now+2); err != nil {
		t.Fatal(err)
	}
	exec := func(query string, args ...any) {
		t.Helper()
		if _, err := st.DB().ExecContext(ctx, query, args...); err != nil {
			t.Fatalf("%s: %v", query, err)
		}
	}
	// Alice and Bob have gather stats; Carol is at the defaults (and still must survive).
	exec(`UPDATE accounts SET mmr = 1450, mmr_games = 7, last_seen_at = ? WHERE id = ?`, now+100, alice.ID)
	exec(`UPDATE accounts SET mmr = 1200, mmr_games = 3, last_seen_at = ? WHERE id = ?`, now+101, bob.ID)
	exec(`UPDATE accounts SET last_seen_at = ? WHERE id = ?`, now+102, carol.ID)

	aliceSession = []byte("alice-session-hash")
	if err := st.CreateSession(ctx, alice.ID, aliceSession, now, now+3600, "reset-test-agent"); err != nil {
		t.Fatal(err)
	}
	if err := st.SaveProfile(ctx, alice.ID, FactionCommunists, "she/her", "gathers and music", now+5); err != nil {
		t.Fatal(err)
	}
	if err := st.SaveProfile(ctx, bob.ID, FactionCommunists, "", "", now+6); err != nil {
		t.Fatal(err)
	}
	if err := st.SaveProfile(ctx, carol.ID, FactionFascists, "", "", now+7); err != nil {
		t.Fatal(err)
	}
	if err := st.SetAvatar(ctx, alice.ID, testAvatarPNG(t), now+8); err != nil {
		t.Fatal(err)
	}
	if clan, err = st.CreateClan(ctx, alice.ID, "Red Star", "RS", now+10); err != nil {
		t.Fatal(err)
	}
	if _, err := st.JoinClan(ctx, bob.ID, "RS", now+11); err != nil {
		t.Fatal(err)
	}
	if out, err := st.SendFriendRequest(ctx, alice.ID, bob.ID, now+20); err != nil || out != FriendRequestSent {
		t.Fatalf("friend request Alice->Bob: %v %v", out, err)
	}
	if err := st.AcceptFriendRequest(ctx, bob.ID, alice.ID, now+21); err != nil {
		t.Fatal(err)
	}
	if out, err := st.SendFriendRequest(ctx, alice.ID, carol.ID, now+22); err != nil || out != FriendRequestSent {
		t.Fatalf("friend request Alice->Carol: %v %v", out, err)
	}
	if _, err := st.SendSocialChat(ctx, alice.ID, ChatChannelFaction, "faction hello", "", now+30); err != nil {
		t.Fatal(err)
	}
	if _, err := st.SendSocialChat(ctx, alice.ID, ChatChannelClan, "clan hello", "", now+31); err != nil {
		t.Fatal(err)
	}
	if _, err := st.SendSocialChat(ctx, alice.ID, ChatChannelDM, "hi bob", "Bob", now+32); err != nil {
		t.Fatal(err)
	}
	if _, err := st.SendSocialChat(ctx, carol.ID, ChatChannelFaction, "fascist hello", "", now+33); err != nil {
		t.Fatal(err)
	}

	// Gather history: one completed two-map gather, one live gather, stats and honours.
	exec(`INSERT INTO matches (id, started_at, ended_at, status, alpha_wins, bravo_wins, drawn_maps, maps_played, winner_team, map1, map2, pick1_team)
		VALUES (1, ?, ?, 'completed', 2, 0, 0, 2, 'alpha', 'ctf_Guardian', 'ctf_Blade', 'alpha')`, now+1000, now+2800)
	exec(`INSERT INTO matches (id, started_at, ended_at, status, alpha_wins, bravo_wins, drawn_maps, maps_played, winner_team, map1, pick1_team)
		VALUES (2, ?, NULL, 'live', 1, 0, 0, 1, NULL, 'ctf_Guardian', 'alpha')`, now+5000)
	exec(`INSERT INTO match_players (match_id, account_id, username, team, captain, mmr_before, mmr_after) VALUES
		(1, ?, 'Alice', 'alpha', 1, 1400, 1450),
		(1, ?, 'Carol', 'alpha', 0, 1000, 1000),
		(1, ?, 'Bob', 'bravo', 1, 1200, 1200),
		(2, ?, 'Alice', 'alpha', 1, 1450, NULL)`, alice.ID, carol.ID, bob.ID, alice.ID)
	exec(`INSERT INTO match_maps (match_id, map_number, map_name, pick_team, pick_kind, winner_team, alpha_caps, bravo_caps, duration_seconds, ended_at) VALUES
		(1, 1, 'ctf_Guardian', 'alpha', 'pick', 'alpha', 5, 3, 600, ?),
		(1, 2, 'ctf_Blade', 'alpha', 'pick', 'alpha', 4, 2, 600, ?)`, now+2000, now+2800)
	exec(`INSERT INTO player_map_stats (match_id, map_number, account_id, team, kills, deaths, damage_dealt, damage_taken, captures, flag_grabs, flag_returns, flag_drops, flag_throws, headshots, shots_fired, shots_hit) VALUES
		(1, 1, ?, 'alpha', 10, 3, 700, 300, 2, 3, 1, 1, 2, 4, 20, 10),
		(1, 1, ?, 'bravo', 5, 8, 350, 700, 0, 1, 0, 2, 1, 1, 15, 5),
		(1, 1, ?, 'alpha', 4, 4, 300, 350, 1, 1, 0, 0, 1, 2, 12, 6),
		(1, 2, ?, 'alpha', 6, 2, 400, 200, 1, 2, 0, 0, 1, 2, 10, 5),
		(1, 2, ?, 'bravo', 2, 6, 250, 400, 0, 0, 0, 1, 0, 0, 8, 2),
		(1, 2, ?, 'alpha', 3, 3, 200, 250, 0, 1, 0, 0, 0, 1, 9, 4)`,
		alice.ID, bob.ID, carol.ID, alice.ID, bob.ID, carol.ID)
	exec(`INSERT INTO gather_honours (match_id, voter_account_id, target_account_id, kind, created_at) VALUES
		(1, ?, ?, 'honour', ?),
		(1, ?, ?, 'dishonour', ?),
		(1, ?, ?, 'honour', ?)`,
		bob.ID, alice.ID, now+2810, carol.ID, alice.ID, now+2811, alice.ID, bob.ID, now+2812)

	// Deathmatch rounds and SSM ratings/matches.
	exec(`INSERT INTO deathmatch_rounds (id, map_name, started_at, ended_at, duration_seconds, reason) VALUES
		(1, 'Arena', ?, ?, 300, 'time'),
		(2, 'Jungle', ?, ?, 240, 'gather')`, now+3000, now+3300, now+3400, now+3640)
	exec(`INSERT INTO deathmatch_stats (round_id, account_id, username, kills, deaths, damage_dealt, damage_taken, headshots, shots_fired, shots_hit) VALUES
		(1, ?, 'Alice', 9, 4, 700, 350, 3, 20, 10),
		(1, ?, 'Bob', 4, 2, 300, 400, 1, 15, 5),
		(2, ?, 'Alice', 3, 1, 200, 100, 1, 10, 4)`, alice.ID, bob.ID, alice.ID)
	exec(`INSERT INTO ssm_ratings (account_id, mmr, games, wins, losses, updated_at) VALUES
		(?, 1080, 3, 2, 1, ?), (?, 1040, 2, 1, 1, ?), (?, 1000, 0, 0, 0, ?)`,
		alice.ID, now+4000, bob.ID, now+4001, carol.ID, now+4002)
	exec(`INSERT INTO ssm_matches (winner_account_id, loser_account_id, winner_fighter, loser_fighter,
			winner_mmr_before, winner_mmr_after, loser_mmr_before, loser_mmr_after, winner_rounds, loser_rounds, ended_at)
		VALUES (?, ?, 'Ryu', 'Ken', 1064, 1080, 1056, 1040, 2, 1, ?)`, alice.ID, bob.ID, now+4100)
	return alice, bob, carol, clan, aliceSession, now
}

var resetTablesForTest = []string{
	"matches", "match_players", "match_maps", "match_map_events", "player_map_stats", "gather_weapon_stats", "gather_honours",
	"deathmatch_rounds", "deathmatch_stats", "deathmatch_weapon_stats", "deathmatch_ratings", "ssm_ratings", "ssm_matches",
}

var keepTablesForTest = []string{
	"accounts", "sessions", "account_profiles", "account_avatars", "clans", "clan_members",
	"friends", "friend_requests", "social_messages",
}

func TestGatherStatsResetScriptDryRunAndApply(t *testing.T) {
	python, script := resetToolPaths(t)
	ctx := context.Background()
	now := int64(1_800_000_000)

	st, err := Open(filepath.Join(t.TempDir(), "gather.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	alice, _, carol, _, aliceSession, now := seedResetScenario(t, st)
	dbPath := ""
	rows, err := st.DB().Query(`PRAGMA database_list`)
	if err != nil {
		t.Fatal(err)
	}
	for rows.Next() {
		var seq int
		var name, file string
		if err := rows.Scan(&seq, &name, &file); err != nil {
			t.Fatal(err)
		}
		if name == "main" {
			dbPath = file
		}
	}
	rows.Close()
	if dbPath == "" {
		t.Fatal("test database has no file path")
	}

	beforeCounts := map[string]int64{}
	for _, table := range append(append([]string{}, resetTablesForTest...), keepTablesForTest...) {
		beforeCounts[table] = resetRowCount(t, st.DB(), table)
	}
	beforePreserved := capturePreservedRows(t, st.DB())
	sequenceNames := []string{"matches", "deathmatch_rounds", "ssm_matches"}
	for _, name := range sequenceNames {
		var n int64
		if err := st.DB().QueryRow(`SELECT COUNT(*) FROM sqlite_sequence WHERE name = ?`, name).Scan(&n); err != nil || n != 1 {
			t.Fatalf("sqlite_sequence before reset for %s: %d %v", name, n, err)
		}
	}
	if beforeCounts["matches"] != 2 || beforeCounts["match_players"] != 4 || beforeCounts["player_map_stats"] != 6 ||
		beforeCounts["gather_honours"] != 3 || beforeCounts["deathmatch_rounds"] != 2 || beforeCounts["deathmatch_stats"] != 3 ||
		beforeCounts["ssm_ratings"] != 3 || beforeCounts["ssm_matches"] != 1 {
		t.Fatalf("unexpected seeded reset counts: %v", beforeCounts)
	}
	if beforeCounts["accounts"] != 3 || beforeCounts["sessions"] != 1 || beforeCounts["clans"] != 1 ||
		beforeCounts["clan_members"] != 2 || beforeCounts["friends"] != 2 || beforeCounts["friend_requests"] != 1 ||
		beforeCounts["social_messages"] != 4 || beforeCounts["account_profiles"] != 3 || beforeCounts["account_avatars"] != 1 {
		t.Fatalf("unexpected seeded preserved counts: %v", beforeCounts)
	}

	// --- Dry run: validates and prints counts, changes nothing, makes no backup ---
	out, code := runResetTool(t, python, script, "--dry-run", "--db", dbPath)
	if code != 0 {
		t.Fatalf("dry run exit %d:\n%s", code, out)
	}
	for _, want := range []string{
		"mode: DRY RUN", "database checks: PRAGMA integrity_check = ok; PRAGMA foreign_key_check = clean",
		"Before:", "accounts: 3; with gather stats (mmr != 1000 or mmr_games != 0): 2",
		"matches                     2", "player_map_stats            6", "ssm_matches                 1",
		"sessions                    1", "social_messages             4",
		"Dry run: nothing was changed and no backup was made.",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("dry run output missing %q:\n%s", want, out)
		}
	}
	for _, table := range append(append([]string{}, resetTablesForTest...), keepTablesForTest...) {
		if got := resetRowCount(t, st.DB(), table); got != beforeCounts[table] {
			t.Fatalf("dry run changed %s: %d -> %d", table, beforeCounts[table], got)
		}
	}
	if got := capturePreservedRows(t, st.DB()); !reflect.DeepEqual(got, beforePreserved) {
		t.Fatal("dry run changed preserved rows")
	}
	backups, err := filepath.Glob(dbPath + ".backup-*")
	if err != nil {
		t.Fatal(err)
	}
	if len(backups) != 0 {
		t.Fatalf("dry run wrote backups: %v", backups)
	}

	// --- Apply: backup, reset in one transaction, verify ---
	out, code = runResetTool(t, python, script, "--apply", "--db", dbPath)
	if code != 0 {
		t.Fatalf("apply exit %d:\n%s", code, out)
	}
	for _, want := range []string{
		"mode: APPLY", "Backing up to: ", "backup verified:", "Reset complete.",
		"accounts reset: 3 update(s) to mmr=1000, mmr_games=0",
		"After:", "accounts: 3; with gather stats (mmr != 1000 or mmr_games != 0): 0",
		"Reset complete.\n  backup: ",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("apply output missing %q:\n%s", want, out)
		}
	}
	backups, err = filepath.Glob(dbPath + ".backup-*")
	if err != nil {
		t.Fatal(err)
	}
	if len(backups) != 1 {
		t.Fatalf("backups after apply: %v", backups)
	}
	backupPath := backups[0]
	if base := filepath.Base(backupPath); !strings.HasPrefix(base, "gather.db.backup-") || len(base) < len("gather.db.backup-20260101-000000") {
		t.Fatalf("backup name convention: %s", base)
	}

	// The backup is a self-contained snapshot of the database before the reset.
	backupDB, err := sql.Open("sqlite", "file:"+backupPath+"?_pragma=busy_timeout(5000)")
	if err != nil {
		t.Fatal(err)
	}
	for _, table := range append(append([]string{}, resetTablesForTest...), keepTablesForTest...) {
		if got := resetRowCount(t, backupDB, table); got != beforeCounts[table] {
			t.Errorf("backup %s: %d, want %d", table, got, beforeCounts[table])
		}
	}
	var backupAliceMMR int
	if err := backupDB.QueryRow(`SELECT mmr FROM accounts WHERE id = ?`, alice.ID).Scan(&backupAliceMMR); err != nil {
		t.Fatal(err)
	}
	if backupAliceMMR != 1450 {
		t.Errorf("backup Alice mmr: %d, want 1450", backupAliceMMR)
	}
	if got := capturePreservedRows(t, backupDB); !reflect.DeepEqual(got, beforePreserved) {
		t.Error("backup preserved rows differ from before")
	}
	var integrity string
	if err := backupDB.QueryRow(`PRAGMA integrity_check`).Scan(&integrity); err != nil || integrity != "ok" {
		t.Errorf("backup integrity: %q %v", integrity, err)
	}
	backupDB.Close()
	if _, err := os.Stat(backupPath + "-wal"); err == nil {
		t.Error("backup left a -wal sidecar; it should be a single plain file")
	}

	// --- Source database: reset tables empty, accounts at 1000/0, preserved untouched ---
	for _, table := range resetTablesForTest {
		if got := resetRowCount(t, st.DB(), table); got != 0 {
			t.Errorf("%s after reset: %d, want 0", table, got)
		}
	}
	for _, table := range keepTablesForTest {
		if got := resetRowCount(t, st.DB(), table); got != beforeCounts[table] {
			t.Errorf("%s after reset: %d, want %d", table, got, beforeCounts[table])
		}
	}
	for _, name := range sequenceNames {
		var n int64
		if err := st.DB().QueryRow(`SELECT COUNT(*) FROM sqlite_sequence WHERE name = ?`, name).Scan(&n); err != nil {
			t.Fatal(err)
		}
		if n != 0 {
			t.Errorf("sqlite_sequence row for reset table %s survived", name)
		}
	}
	if got := capturePreservedRows(t, st.DB()); !reflect.DeepEqual(got, beforePreserved) {
		t.Fatalf("preserved rows changed by the reset:\nbefore:\n%s\nafter:\n%s", strings.Join(beforePreserved, "\n"), strings.Join(got, "\n"))
	}

	// Leaderboard: every account at 1000 MMR / 0 games / no honours, ordered by username.
	board, err := st.Leaderboard(ctx, 50)
	if err != nil {
		t.Fatal(err)
	}
	if len(board) != 3 || board[0].Username != "Alice" || board[1].Username != "Bob" || board[2].Username != "Carol" {
		t.Fatalf("leaderboard after reset: %+v", board)
	}
	for i, a := range board {
		if a.MMR != 1000 || a.MMRGames != 0 || a.Honour != 0 || a.Dishonour != 0 || a.HonourScore != 0 {
			t.Errorf("leaderboard[%d] not reset: %+v", i, a)
		}
	}
	if board[0].ID != alice.ID || board[0].CreatedAt != alice.CreatedAt || board[0].LastSeenAt != now+100 {
		t.Errorf("Alice identity not preserved: %+v", board[0])
	}

	// Account reads: login hash and session intact, profile keeps social fields and clan
	// while all gather/deathmatch/SSM numbers are zero.
	id, hash, err := st.PasswordHash(ctx, "Alice")
	if err != nil || id != alice.ID || hash != "hash-alice" {
		t.Fatalf("Alice password hash after reset: %d %q %v", id, hash, err)
	}
	if got, err := st.SessionAccount(ctx, aliceSession, now+2000); err != nil || got.ID != alice.ID || got.MMR != 1000 || got.MMRGames != 0 {
		t.Fatalf("session after reset: %+v %v", got, err)
	}
	profile, err := st.ProfileByID(ctx, alice.ID)
	if err != nil {
		t.Fatal(err)
	}
	if profile.Account.MMR != 1000 || profile.Account.MMRGames != 0 || profile.Account.Honour != 0 || profile.Account.HonourScore != 0 {
		t.Errorf("Alice account stats not reset: %+v", profile.Account)
	}
	if profile.Stats != (Stats{}) || profile.Deathmatch != (DeathmatchStats{}) || profile.SSM != (SSMRating{MMR: 1000}) || len(profile.Recent) != 0 {
		t.Errorf("Alice gather/deathmatch/SSM profile not reset: stats=%+v dm=%+v ssm=%+v recent=%d", profile.Stats, profile.Deathmatch, profile.SSM, len(profile.Recent))
	}
	if profile.Faction != FactionCommunists || profile.Gender != "she/her" || profile.Hobbies != "gathers and music" ||
		profile.AvatarURL == "" || profile.UpdatedAt != now+5 {
		t.Errorf("Alice social profile changed: %+v", profile.ProfileDetails)
	}
	if profile.Clan == nil || profile.Clan.Tag != "RS" || len(profile.Clan.Roster) != 2 {
		t.Errorf("Alice clan changed: %+v", profile.Clan)
	}
	carolProfile, err := st.ProfileByUsername(ctx, "carol")
	if err != nil {
		t.Fatal(err)
	}
	if carolProfile.Faction != FactionFascists || carolProfile.Clan != nil || carolProfile.SSM != (SSMRating{MMR: 1000}) || carolProfile.Stats != (Stats{}) {
		t.Errorf("Carol profile after reset: %+v", carolProfile)
	}

	// Empty deathmatch and SSM boards; clan/faction stats keep the community but read 0.
	if entries, err := st.DeathmatchLeaderboard(ctx, 50); err != nil || len(entries) != 0 {
		t.Errorf("deathmatch board after reset: %+v %v", entries, err)
	}
	if entries, err := st.SSMLeaderboard(ctx, 50); err != nil || len(entries) != 0 {
		t.Errorf("SSM board after reset: %+v %v", entries, err)
	}
	clanStats, err := st.ClanStatsForTag(ctx, "RS")
	if err != nil {
		t.Fatal(err)
	}
	if clanStats.Name != "Red Star" || clanStats.MemberCount != 2 || clanStats.AverageMMR != 1000.0 ||
		clanStats.Gathers != 0 || clanStats.Wins != 0 || clanStats.Losses != 0 || clanStats.Kills != 0 ||
		clanStats.Deaths != 0 || clanStats.KDRatio != 0 || clanStats.Captures != 0 || len(clanStats.Roster) != 2 {
		t.Errorf("clan stats after reset: %+v", clanStats)
	}
	for _, m := range clanStats.Roster {
		if m.MMR != 1000 || m.Gathers != 0 || m.Kills != 0 || m.KDRatio != 0 || m.Captures != 0 {
			t.Errorf("clan roster member not reset: %+v", m)
		}
	}
	factions, err := st.FactionStats(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if len(factions) != 2 || factions[0].Faction != FactionCommunists || factions[1].Faction != FactionFascists {
		t.Fatalf("faction stats after reset: %+v", factions)
	}
	if factions[0].MemberCount != 2 || factions[0].ClanCount != 1 || factions[0].AverageMMR != 1000.0 ||
		factions[0].Gathers != 0 || factions[0].Kills != 0 || factions[0].Captures != 0 ||
		len(factions[0].Clans) != 1 || len(factions[0].TopMembers) != 2 {
		t.Errorf("communist faction stats after reset: %+v", factions[0])
	}
	if factions[1].MemberCount != 1 || factions[1].ClanCount != 0 || factions[1].AverageMMR != 1000.0 ||
		factions[1].Gathers != 0 || len(factions[1].TopMembers) != 1 || factions[1].TopMembers[0].Username != "Carol" {
		t.Errorf("fascist faction stats after reset: %+v", factions[1])
	}

	// Friends, requests, chat and overview survive.
	friends, err := st.Friends(ctx, alice.ID)
	if err != nil || len(friends) != 1 || friends[0].Username != "Bob" || friends[0].Since != now+21 {
		t.Errorf("friends after reset: %+v %v", friends, err)
	}
	if reqs, err := st.IncomingFriendRequests(ctx, carol.ID); err != nil || len(reqs) != 1 || reqs[0].Username != "Alice" {
		t.Errorf("incoming request after reset: %+v %v", reqs, err)
	}
	if reqs, err := st.OutgoingFriendRequests(ctx, alice.ID); err != nil || len(reqs) != 1 || reqs[0].Username != "Carol" {
		t.Errorf("outgoing request after reset: %+v %v", reqs, err)
	}
	aliceChat, err := st.SocialChatMessages(ctx, alice.ID, 0, 50)
	if err != nil || len(aliceChat) != 3 {
		t.Fatalf("Alice chat after reset: %d %v", len(aliceChat), err)
	}
	for i, want := range []string{"faction hello", "clan hello", "hi bob"} {
		if aliceChat[i].Text != want {
			t.Errorf("Alice chat[%d]: %q, want %q", i, aliceChat[i].Text, want)
		}
	}
	if chat, err := st.SocialChatMessages(ctx, carol.ID, 0, 50); err != nil || len(chat) != 1 || chat[0].Text != "fascist hello" {
		t.Errorf("Carol chat after reset: %+v %v", chat, err)
	}
	overview, err := st.Overview(ctx)
	if err != nil || overview.Players != 3 || overview.Matches != 0 || overview.MapsPlayed != 0 || overview.Captures != 0 {
		t.Errorf("overview after reset: %+v %v", overview, err)
	}

	// --- Idempotent: a second --apply resets nothing, keeps everything, and takes a new
	// backup in a custom (space-containing) directory ---
	backupDir := filepath.Join(t.TempDir(), "off peak backups")
	out, code = runResetTool(t, python, script, "--apply", "--db", dbPath, "--backup-dir", backupDir)
	if code != 0 {
		t.Fatalf("second apply exit %d:\n%s", code, out)
	}
	if !strings.Contains(out, "Before:\n  accounts: 3; with gather stats (mmr != 1000 or mmr_games != 0): 0") {
		t.Errorf("second apply before counts not zero:\n%s", out)
	}
	if !strings.Contains(out, "accounts reset: 3 update(s) to mmr=1000, mmr_games=0; autoincrement counters cleared: 0") {
		t.Errorf("second apply cleared rows or counters:\n%s", out)
	}
	if got := capturePreservedRows(t, st.DB()); !reflect.DeepEqual(got, beforePreserved) {
		t.Error("second apply changed preserved rows")
	}
	for _, table := range resetTablesForTest {
		if got := resetRowCount(t, st.DB(), table); got != 0 {
			t.Errorf("%s after second apply: %d, want 0", table, got)
		}
	}
	allBackups, err := filepath.Glob(filepath.Join(backupDir, "gather.db.backup-*"))
	if err != nil || len(allBackups) != 1 {
		t.Fatalf("custom-backup-dir backups: %v %v", allBackups, err)
	}
	// The original backup is still in the database's directory and the two names differ.
	sameDir, err := filepath.Glob(dbPath + ".backup-*")
	if err != nil || len(sameDir) != 1 || sameDir[0] == allBackups[0] {
		t.Fatalf("backup files after second apply: %v / %v", sameDir, allBackups)
	}
}

func TestGatherStatsResetScriptRejectsBadInputs(t *testing.T) {
	python, script := resetToolPaths(t)
	dir := t.TempDir()

	// Missing database: error, nothing created.
	missing := filepath.Join(dir, "missing.db")
	out, code := runResetTool(t, python, script, "--dry-run", "--db", missing)
	if code == 0 || !strings.Contains(out, "database not found") {
		t.Fatalf("missing database: exit %d:\n%s", code, out)
	}
	if _, err := os.Stat(missing); err == nil {
		t.Fatal("missing database path was created")
	}

	// Not a SQLite database at all.
	junk := filepath.Join(dir, "junk.db")
	if err := os.WriteFile(junk, []byte("this is not a sqlite database"), 0o644); err != nil {
		t.Fatal(err)
	}
	out, code = runResetTool(t, python, script, "--apply", "--db", junk)
	if code == 0 || !strings.Contains(out, "error:") {
		t.Fatalf("junk database: exit %d:\n%s", code, out)
	}
	if got, _ := os.ReadFile(junk); string(got) != "this is not a sqlite database" {
		t.Fatalf("junk database was modified: %q", got)
	}

	// A valid SQLite file that is not the gather database: refuses and names the missing
	// tables, without creating a backup or changing anything.
	other := filepath.Join(dir, "other.db")
	raw, err := sql.Open("sqlite", "file:"+other)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := raw.Exec(`CREATE TABLE unrelated (x INTEGER)`); err != nil {
		t.Fatal(err)
	}
	raw.Close()
	out, code = runResetTool(t, python, script, "--apply", "--db", other)
	if code == 0 || !strings.Contains(out, "not a Soldat Reloaded gather database") || !strings.Contains(out, "missing table(s):") {
		t.Fatalf("non-gather database: exit %d:\n%s", code, out)
	}
	if backups, _ := filepath.Glob(other + ".backup-*"); len(backups) != 0 {
		t.Fatalf("backup made for a non-gather database: %v", backups)
	}
	raw, err = sql.Open("sqlite", "file:"+other)
	if err != nil {
		t.Fatal(err)
	}
	defer raw.Close()
	var unrelated, accounts int
	if err := raw.QueryRow(`SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'unrelated'`).Scan(&unrelated); err != nil || unrelated != 1 {
		t.Fatalf("unrelated table after refused reset: %d %v", unrelated, err)
	}
	if err := raw.QueryRow(`SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'accounts'`).Scan(&accounts); err != nil || accounts != 0 {
		t.Fatalf("accounts table created by refused reset: %d %v", accounts, err)
	}

	// Both modes at once is a usage error.
	st, err := Open(filepath.Join(dir, "gather.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	dbPath := filepath.Join(dir, "gather.db")
	out, code = runResetTool(t, python, script, "--dry-run", "--apply", "--db", dbPath)
	if code == 0 || !strings.Contains(out, "not allowed with argument") {
		t.Fatalf("--dry-run --apply: exit %d:\n%s", code, out)
	}
	if backups, _ := filepath.Glob(dbPath + ".backup-*"); len(backups) != 0 {
		t.Fatalf("backup made for a usage error: %v", backups)
	}
}
