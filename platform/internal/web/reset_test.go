package web

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"soldatreloaded/platform/internal/store"
)

// resetProfileView is the public profile JSON as the reset test checks it: the flattened
// social fields, the reset gather/deathmatch/SSF3 blocks, and the preserved clan.
type resetProfileView struct {
	Account    store.Account         `json:"account"`
	Stats      store.Stats           `json:"stats"`
	Deathmatch store.DeathmatchStats `json:"deathmatch"`
	store.ProfileDetails
	Clan   *store.Clan         `json:"clan"`
	SSF3   store.SSF3Rating    `json:"ssf3"`
	Recent []store.RecentMatch `json:"recent"`
}

func webResetTool(t *testing.T) (python, script string) {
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

func runWebReset(t *testing.T, python, script string, args ...string) (string, int) {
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
	return string(out), code
}

// TestGatherStatsResetKeepsLoginCommunityAndResetsReads drives the host reset tool against
// a live test server's database and then checks every public read path: login still
// works, the leaderboard/profile/API and pages show 1000 MMR, 0 games and no gather,
// deathmatch or SSF3 history, while factions, clan, friends and chat are untouched.
func TestGatherStatsResetKeepsLoginCommunityAndResetsReads(t *testing.T) {
	python, script := webResetTool(t)
	ts, _, st := newTestServer(t)
	base := ts.URL
	ctx := context.Background()
	now := int64(1_800_000_000)
	const password = "correct horse battery"

	aliceClient, alice := webRegister(t, ts, "Alice")
	bob := registerAccount(t, ts, "Bob", password)
	carol := registerAccount(t, ts, "Carol", password)
	aliceID, bobID, carolID := alice.Account.ID, bob.Account.ID, carol.Account.ID
	exec := func(query string, args ...any) {
		t.Helper()
		if _, err := st.DB().ExecContext(ctx, query, args...); err != nil {
			t.Fatalf("%s: %v", query, err)
		}
	}
	exec(`UPDATE accounts SET mmr = 1450, mmr_games = 7, last_seen_at = ? WHERE id = ?`, now+100, aliceID)
	exec(`UPDATE accounts SET mmr = 1200, mmr_games = 3, last_seen_at = ? WHERE id = ?`, now+101, bobID)
	exec(`UPDATE accounts SET last_seen_at = ? WHERE id = ?`, now+102, carolID)
	if err := st.SaveProfile(ctx, aliceID, store.FactionCommunists, "she/her", "gathers and music", now+5); err != nil {
		t.Fatal(err)
	}
	if err := st.SaveProfile(ctx, bobID, store.FactionCommunists, "", "", now+6); err != nil {
		t.Fatal(err)
	}
	if err := st.SaveProfile(ctx, carolID, store.FactionFascists, "", "", now+7); err != nil {
		t.Fatal(err)
	}
	if _, err := st.CreateClan(ctx, aliceID, "Red Star", "RS", now+10); err != nil {
		t.Fatal(err)
	}
	if _, err := st.JoinClan(ctx, bobID, "RS", now+11); err != nil {
		t.Fatal(err)
	}
	if out, err := st.SendFriendRequest(ctx, aliceID, bobID, now+20); err != nil || out != store.FriendRequestSent {
		t.Fatalf("friend request Alice->Bob: %v %v", out, err)
	}
	if err := st.AcceptFriendRequest(ctx, bobID, aliceID, now+21); err != nil {
		t.Fatal(err)
	}
	if out, err := st.SendFriendRequest(ctx, aliceID, carolID, now+22); err != nil || out != store.FriendRequestSent {
		t.Fatalf("friend request Alice->Carol: %v %v", out, err)
	}
	for _, c := range []struct {
		id      int64
		channel string
		text    string
		to      string
	}{
		{aliceID, store.ChatChannelFaction, "faction hello", ""},
		{aliceID, store.ChatChannelClan, "clan hello", ""},
		{aliceID, store.ChatChannelDM, "hi bob", "Bob"},
		{carolID, store.ChatChannelFaction, "fascist hello", ""},
	} {
		if _, err := st.SendSocialChat(ctx, c.id, c.channel, c.text, c.to, now+30); err != nil {
			t.Fatalf("chat %q: %v", c.text, err)
		}
	}

	// One completed gather with stats and honours, deathmatch rounds, SSF3 rating/match.
	exec(`INSERT INTO matches (id, started_at, ended_at, status, alpha_wins, bravo_wins, drawn_maps, maps_played, winner_team, map1, map2, pick1_team)
		VALUES (1, ?, ?, 'completed', 2, 0, 0, 2, 'alpha', 'ctf_Guardian', 'ctf_Blade', 'alpha')`, now+1000, now+2800)
	exec(`INSERT INTO match_players (match_id, account_id, username, team, captain, mmr_before, mmr_after) VALUES
		(1, ?, 'Alice', 'alpha', 1, 1400, 1450),
		(1, ?, 'Carol', 'alpha', 0, 1000, 1000),
		(1, ?, 'Bob', 'bravo', 1, 1200, 1200)`, aliceID, carolID, bobID)
	exec(`INSERT INTO match_maps (match_id, map_number, map_name, pick_team, pick_kind, winner_team, alpha_caps, bravo_caps, duration_seconds, ended_at) VALUES
		(1, 1, 'ctf_Guardian', 'alpha', 'pick', 'alpha', 5, 3, 600, ?),
		(1, 2, 'ctf_Blade', 'alpha', 'pick', 'alpha', 4, 2, 600, ?)`, now+2000, now+2800)
	exec(`INSERT INTO player_map_stats (match_id, map_number, account_id, team, kills, deaths, captures, headshots, shots_fired, shots_hit) VALUES
		(1, 1, ?, 'alpha', 10, 3, 2, 4, 20, 10),
		(1, 1, ?, 'bravo', 5, 8, 0, 1, 15, 5),
		(1, 2, ?, 'alpha', 6, 2, 1, 2, 10, 5),
		(1, 2, ?, 'bravo', 2, 6, 0, 0, 8, 2)`, aliceID, bobID, aliceID, bobID)
	exec(`INSERT INTO gather_honours (match_id, voter_account_id, target_account_id, kind, created_at) VALUES
		(1, ?, ?, 'honour', ?), (1, ?, ?, 'dishonour', ?)`,
		bobID, aliceID, now+2810, carolID, aliceID, now+2811)
	seedDeathmatch(t, st, aliceID, bobID)
	exec(`INSERT INTO ssf3_ratings (account_id, mmr, games, wins, losses, updated_at) VALUES
		(?, 1080, 3, 2, 1, ?), (?, 1040, 2, 1, 1, ?)`, aliceID, now+4000, bobID, now+4001)
	exec(`INSERT INTO ssf3_matches (winner_account_id, loser_account_id, winner_fighter, loser_fighter,
			winner_mmr_before, winner_mmr_after, loser_mmr_before, loser_mmr_after, winner_rounds, loser_rounds, ended_at)
		VALUES (?, ?, 'Ryu', 'Ken', 1064, 1080, 1056, 1040, 2, 1, ?)`, aliceID, bobID, now+4100)

	// Sanity: before the reset the profile does show the old numbers.
	resp := get(t, ts.Client(), base+"/api/players/Alice")
	beforeText := body(t, resp)
	if resp.StatusCode != http.StatusOK || !strings.Contains(beforeText, `"mmr":1450,"mmr_games":7`) ||
		!strings.Contains(beforeText, `"rounds":2,"kills":12,"deaths":5`) ||
		!strings.Contains(beforeText, `"ssf3":{"mmr":1080,"games":3,"wins":2,"losses":1,`) {
		t.Fatalf("/api/players/Alice before reset: %d %s", resp.StatusCode, beforeText)
	}

	// The test database is a file (newTestServer opens one in t.TempDir()); locate it.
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

	out, code := runWebReset(t, python, script, "--apply", "--db", dbPath)
	if code != 0 {
		t.Fatalf("reset tool exit %d:\n%s", code, out)
	}
	if !strings.Contains(out, "Reset complete.") {
		t.Fatalf("reset output:\n%s", out)
	}
	backups, err := filepath.Glob(dbPath + ".backup-*")
	if err != nil || len(backups) != 1 {
		t.Fatalf("backups after reset: %v %v", backups, err)
	}

	// --- Login with the same password still works; an old session token still works ---
	loginPayload, _ := json.Marshal(credentials{Username: "alice", Password: password})
	loginResp, err := ts.Client().Post(base+"/api/auth/login", "application/json", bytes.NewReader(loginPayload))
	if err != nil {
		t.Fatal(err)
	}
	loginText := body(t, loginResp)
	var signed authResponse
	if err := json.Unmarshal([]byte(loginText), &signed); err != nil || loginResp.StatusCode != http.StatusOK || signed.Token == "" {
		t.Fatalf("login after reset: %d %s", loginResp.StatusCode, loginText)
	}
	if !strings.Contains(loginText, `"mmr":1000,"mmr_games":0`) {
		t.Errorf("login response account not reset: %s", loginText)
	}
	badPayload, _ := json.Marshal(credentials{Username: "alice", Password: "wrong password"})
	badResp, err := ts.Client().Post(base+"/api/auth/login", "application/json", bytes.NewReader(badPayload))
	if err != nil {
		t.Fatal(err)
	}
	body(t, badResp)
	if badResp.StatusCode != http.StatusUnauthorized {
		t.Errorf("wrong password after reset: %d, want 401", badResp.StatusCode)
	}
	// The token issued when the account was registered (a sessions row) is still valid.
	req, _ := http.NewRequest("GET", base+"/api/me", nil)
	req.Header.Set("Authorization", "Bearer "+alice.Token)
	meResp, err := ts.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	meText := body(t, meResp)
	if meResp.StatusCode != http.StatusOK {
		t.Fatalf("/api/me with the old token after reset: %d %s", meResp.StatusCode, meText)
	}
	if !strings.Contains(meText, `"mmr":1000,"mmr_games":0`) ||
		!strings.Contains(meText, `"ssf3":{"mmr":1000,"games":0,"wins":0,"losses":0,"win_rate":0}`) {
		t.Errorf("/api/me after reset not at defaults: %s", meText)
	}

	// --- Leaderboard API: all at 1000/0, no honours; stats zero ---
	resp = get(t, ts.Client(), base+"/api/leaderboard")
	lbText := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/api/leaderboard after reset: %d %s", resp.StatusCode, lbText)
	}
	var lb struct {
		Players []struct {
			Account store.Account `json:"account"`
			Stats   store.Stats   `json:"stats"`
		} `json:"players"`
	}
	if err := json.Unmarshal([]byte(lbText), &lb); err != nil {
		t.Fatalf("/api/leaderboard JSON: %v: %s", err, lbText)
	}
	if len(lb.Players) != 3 {
		t.Fatalf("/api/leaderboard players after reset: %d", len(lb.Players))
	}
	names := map[string]bool{}
	for _, p := range lb.Players {
		names[p.Account.Username] = true
		if p.Account.MMR != 1000 || p.Account.MMRGames != 0 || p.Account.Honour != 0 ||
			p.Account.Dishonour != 0 || p.Account.HonourScore != 0 || p.Stats != (store.Stats{}) {
			t.Errorf("/api/leaderboard player not reset: %+v stats=%+v", p.Account, p.Stats)
		}
	}
	if !names["Alice"] || !names["Bob"] || !names["Carol"] {
		t.Errorf("/api/leaderboard after reset doesn't list every account: %v", names)
	}
	for _, want := range []string{`"mmr":1000,"mmr_games":0`, `"honour":0,"dishonour":0,"honour_score":0`, `"stats":{"matches":0,"match_wins":0`} {
		if !strings.Contains(lbText, want) {
			t.Errorf("/api/leaderboard after reset missing %q: %s", want, lbText)
		}
	}

	// --- Deathmatch and SSF3 boards are empty; home counts are zero ---
	if resp = get(t, ts.Client(), base+"/api/deathmatch"); resp.StatusCode != http.StatusOK {
		t.Fatalf("/api/deathmatch after reset: %d", resp.StatusCode)
	}
	if text := body(t, resp); strings.TrimSpace(text) != `{"entries":[]}` {
		t.Errorf("/api/deathmatch after reset: %q", text)
	}
	if resp = get(t, ts.Client(), base+"/api/ssf3"); resp.StatusCode != http.StatusOK {
		t.Fatalf("/api/ssf3 after reset: %d", resp.StatusCode)
	}
	if text := body(t, resp); strings.TrimSpace(text) != `{"entries":[]}` {
		t.Errorf("/api/ssf3 after reset: %q", text)
	}
	resp = get(t, ts.Client(), base+"/")
	home := body(t, resp)
	if resp.StatusCode != http.StatusOK || !strings.Contains(home, "No results yet.") ||
		!strings.Contains(home, "<b>0</b><span>completed gathers</span>") {
		t.Errorf("home after reset: %d", resp.StatusCode)
	}

	// --- Profile API and page: reset numbers, preserved faction/clan ---
	resp = get(t, ts.Client(), base+"/api/players/Alice")
	playerText := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/api/players/Alice after reset: %d %s", resp.StatusCode, playerText)
	}
	var profile resetProfileView
	if err := json.Unmarshal([]byte(playerText), &profile); err != nil {
		t.Fatalf("/api/players/Alice JSON after reset: %v: %s", err, playerText)
	}
	if profile.Account.ID != aliceID || profile.Account.Username != "Alice" || profile.Account.MMR != 1000 ||
		profile.Account.MMRGames != 0 || profile.Account.Honour != 0 || profile.Account.HonourScore != 0 {
		t.Errorf("profile account not reset: %+v", profile.Account)
	}
	if profile.Stats != (store.Stats{}) || profile.Deathmatch != (store.DeathmatchStats{}) ||
		profile.SSF3 != (store.SSF3Rating{MMR: 1000}) || len(profile.Recent) != 0 {
		t.Errorf("profile gather/deathmatch/SSF3 data not reset: stats=%+v dm=%+v ssf3=%+v recent=%d",
			profile.Stats, profile.Deathmatch, profile.SSF3, len(profile.Recent))
	}
	if profile.Faction != store.FactionCommunists || profile.Gender != "she/her" || profile.Hobbies != "gathers and music" ||
		profile.Clan == nil || profile.Clan.Tag != "RS" {
		t.Errorf("profile social fields changed: faction=%q gender=%q hobbies=%q clan=%+v", profile.Faction, profile.Gender, profile.Hobbies, profile.Clan)
	}
	for _, want := range []string{
		`"mmr":1000,"mmr_games":0`,
		`"ssf3":{"mmr":1000,"games":0,"wins":0,"losses":0,"win_rate":0}`,
		`"deathmatch":{"rounds":0,"kills":0,"deaths":0`,
		`"stats":{"matches":0,"match_wins":0,"match_losses":0,"match_draws":0,"maps_played":0`,
		`"faction":"communists","gender":"she/her","hobbies":"gathers and music"`,
		`"clan":{"id":`,
	} {
		if !strings.Contains(playerText, want) {
			t.Errorf("/api/players/Alice after reset missing %q: %s", want, playerText)
		}
	}

	resp = get(t, ts.Client(), base+"/player/Alice")
	page := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/player/Alice after reset: %d", resp.StatusCode)
	}
	for _, want := range []string{
		"No deathmatch rounds yet.", "No SSF3 games yet.", "No completed gathers yet.",
		"Red Star", ">1000<",
	} {
		if !strings.Contains(page, want) {
			t.Errorf("/player/Alice after reset missing %q", want)
		}
	}
	for _, gone := range []string{"1450", "1080", "Gather #1", "3.20"} {
		if strings.Contains(page, gone) {
			t.Errorf("/player/Alice after reset still shows old stats %q", gone)
		}
	}

	// --- Clan and faction stats keep the community, read zero ---
	resp = get(t, ts.Client(), base+"/clans")
	clansPage := body(t, resp)
	for _, want := range []string{"Red Star", "Communists", `href="/clans/RS"`, "1000.0", ">0.00<"} {
		if resp.StatusCode != http.StatusOK || !strings.Contains(clansPage, want) {
			t.Errorf("/clans after reset missing %q (status %d)", want, resp.StatusCode)
		}
	}
	resp = get(t, ts.Client(), base+"/clans/RS")
	clanPage := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/clans/RS after reset: %d", resp.StatusCode)
	}
	for _, want := range []string{"[RS] Red Star", "2 current members", "Alice", "Bob", "Owner", "Member", "1000.0", "0.00"} {
		if !strings.Contains(clanPage, want) {
			t.Errorf("/clans/RS after reset missing %q", want)
		}
	}
	if strings.Contains(clanPage, ">7<") || strings.Contains(clanPage, ">12<") {
		t.Error("/clans/RS after reset still shows old gather counts")
	}
	resp = get(t, ts.Client(), base+"/factions")
	factionsPage := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/factions after reset: %d", resp.StatusCode)
	}
	for _, want := range []string{
		"Communists", "Fascists", "Clans (1)", "Top members by MMR",
		`href="/player/Alice"`, `href="/player/Bob"`, `href="/player/Carol"`, "1000.0",
	} {
		if !strings.Contains(factionsPage, want) {
			t.Errorf("/factions after reset missing %q", want)
		}
	}

	// --- Social: friends, requests, clan, faction and chat messages are intact ---
	req, _ = http.NewRequest("GET", base+"/api/social", nil)
	req.Header.Set("Authorization", "Bearer "+alice.Token)
	socialResp, err := ts.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	socialText := body(t, socialResp)
	if socialResp.StatusCode != http.StatusOK {
		t.Fatalf("/api/social after reset: %d %s", socialResp.StatusCode, socialText)
	}
	var social struct {
		Profile  store.ProfileDetails  `json:"profile"`
		Clan     *store.Clan           `json:"clan"`
		Friends  []store.Friend        `json:"friends"`
		Incoming []store.FriendRequest `json:"incoming_requests"`
		Outgoing []store.FriendRequest `json:"outgoing_requests"`
	}
	if err := json.Unmarshal([]byte(socialText), &social); err != nil {
		t.Fatalf("/api/social JSON after reset: %v: %s", err, socialText)
	}
	if social.Profile.Faction != store.FactionCommunists || social.Profile.Gender != "she/her" ||
		social.Profile.Hobbies != "gathers and music" {
		t.Errorf("/api/social profile after reset: %+v", social.Profile)
	}
	if social.Clan == nil || social.Clan.Tag != "RS" {
		t.Errorf("/api/social clan after reset: %+v", social.Clan)
	}
	if len(social.Friends) != 1 || social.Friends[0].Username != "Bob" || social.Friends[0].Since != now+21 {
		t.Errorf("/api/social friends after reset: %+v", social.Friends)
	}
	if len(social.Incoming) != 0 {
		t.Errorf("/api/social incoming requests after reset: %+v", social.Incoming)
	}
	if len(social.Outgoing) != 1 || social.Outgoing[0].Username != "Carol" {
		t.Errorf("/api/social outgoing requests after reset: %+v", social.Outgoing)
	}

	resp = get(t, aliceClient, base+"/social")
	socialPage := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/social page after reset: %d", resp.StatusCode)
	}
	for _, want := range []string{"Red Star", "Bob"} {
		if !strings.Contains(socialPage, want) {
			t.Errorf("/social page after reset missing %q", want)
		}
	}

	// Chat messages survive the reset (the same 3 Alice could see before).
	chatResp, chatText := chatGet(t, ts.Client(), base, alice.Token, "")
	if chatResp.StatusCode != http.StatusOK {
		t.Fatalf("chat after reset: %d %s", chatResp.StatusCode, chatText)
	}
	chat := decodeChat(t, chatText)
	if len(chat.Messages) != 3 {
		t.Fatalf("Alice chat after reset: %d messages: %s", len(chat.Messages), chatText)
	}
	for i, want := range []string{"faction hello", "clan hello", "hi bob"} {
		if chat.Messages[i].Text != want {
			t.Errorf("Alice chat[%d]: %q, want %q", i, chat.Messages[i].Text, want)
		}
	}

	// The backup holds the pre-reset numbers.
	backupDB, err := sql.Open("sqlite", "file:"+backups[0]+"?_pragma=busy_timeout(5000)")
	if err != nil {
		t.Fatal(err)
	}
	defer backupDB.Close()
	var gotMMR int
	if err := backupDB.QueryRow(`SELECT mmr FROM accounts WHERE id = ?`, aliceID).Scan(&gotMMR); err != nil || gotMMR != 1450 {
		t.Errorf("backup Alice mmr: %d %v", gotMMR, err)
	}
	for table, want := range map[string]int{"matches": 1, "deathmatch_rounds": 2, "ssf3_matches": 1, "social_messages": 4} {
		var n int
		if err := backupDB.QueryRow(`SELECT COUNT(*) FROM ` + table).Scan(&n); err != nil || n != want {
			t.Errorf("backup %s: %d, want %d (%v)", table, n, want, err)
		}
	}
}
