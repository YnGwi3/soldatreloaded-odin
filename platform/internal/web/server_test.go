package web

import (
	"bytes"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"net/http/cookiejar"
	"net/http/httptest"
	"net/url"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"

	"soldatreloaded/platform/internal/store"
)

func newTestServer(t *testing.T) (*httptest.Server, *Server, *store.Store) {
	t.Helper()
	st, err := store.Open(filepath.Join(t.TempDir(), "gather.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	cfg := DefaultConfig()
	cfg.DatabasePath = "unused"
	cfg.PublicURL = "https://gather.test"
	cfg.GitHubRepository = "example/soldat"
	cfg.TrustProxy = false
	cfg.LobbyTTL = 150 * time.Millisecond
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	srv, err := New(cfg, st, log)
	if err != nil {
		t.Fatal(err)
	}
	ts := httptest.NewServer(srv.Handler())
	t.Cleanup(ts.Close)
	return ts, srv, st
}

func get(t *testing.T, client *http.Client, url string) *http.Response {
	t.Helper()
	resp, err := client.Get(url)
	if err != nil {
		t.Fatal(err)
	}
	return resp
}

func body(t *testing.T, resp *http.Response) string {
	t.Helper()
	defer resp.Body.Close()
	b, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func TestPagesRender(t *testing.T) {
	ts, _, _ := newTestServer(t)
	client := ts.Client()
	pages := []struct {
		path string
		want string
	}{
		{"/", "Fast hands. Smart routes."},
		{"/tutorial", "How to play Soldat Reloaded gathers"},
		{"/leaderboard", "Gather leaderboard"},
		{"/leaderboard", "Deathmatch ranking"},
		{"/roadmap", "Roadmap"},
		{"/ssf3", "SSF3"},
		{"/downloads", "https://github.com/example/soldat/releases/latest/download/soldatreloaded-linux.zip"},
		{"/servers", "Public servers"},
		{"/login", "Sign in to your account"},
		{"/register", "Create your account"},
	}
	for _, p := range pages {
		resp := get(t, client, ts.URL+p.path)
		text := body(t, resp)
		if resp.StatusCode != http.StatusOK {
			t.Errorf("%s: status %d", p.path, resp.StatusCode)
		}
		if !strings.Contains(text, p.want) {
			t.Errorf("%s: missing %q", p.path, p.want)
		}
		if strings.Contains(text, "{{") || strings.Contains(text, "%!") {
			t.Errorf("%s: template output looks unfinished", p.path)
		}
	}
	resp := get(t, client, ts.URL+"/player/nobody")
	if resp.StatusCode != http.StatusNotFound {
		t.Errorf("missing player: status %d", resp.StatusCode)
	}
	body(t, resp)
}

func TestAPIRegisterLoginMeLogout(t *testing.T) {
	ts, _, _ := newTestServer(t)
	client := ts.Client()
	register := func(username, password string) (*http.Response, authResponse) {
		t.Helper()
		payload, _ := json.Marshal(credentials{Username: username, Password: password})
		resp, err := client.Post(ts.URL+"/api/auth/register", "application/json", bytes.NewReader(payload))
		if err != nil {
			t.Fatal(err)
		}
		var out authResponse
		text := body(t, resp)
		_ = json.Unmarshal([]byte(text), &out)
		return resp, out
	}
	resp, auth := register("Rattle", "correct horse battery")
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("register: %d", resp.StatusCode)
	}
	if len(auth.Token) < 40 || auth.Account.Username != "Rattle" || auth.Account.MMR != 1000 {
		t.Fatalf("register response: %+v", auth)
	}
	resp, _ = register("rattle", "another password")
	if resp.StatusCode != http.StatusConflict {
		t.Fatalf("duplicate register: %d", resp.StatusCode)
	}

	login := func(username, password string) (*http.Response, authResponse) {
		t.Helper()
		payload, _ := json.Marshal(credentials{Username: username, Password: password})
		resp, err := client.Post(ts.URL+"/api/auth/login", "application/json", bytes.NewReader(payload))
		if err != nil {
			t.Fatal(err)
		}
		var out authResponse
		_ = json.Unmarshal([]byte(body(t, resp)), &out)
		return resp, out
	}
	if resp, _ := login("RATTLE", "wrong password"); resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("wrong login: %d", resp.StatusCode)
	}
	resp, signed := login("rattle", "correct horse battery")
	if resp.StatusCode != http.StatusOK || signed.Token == "" {
		t.Fatalf("login: %d %+v", resp.StatusCode, signed)
	}

	req, _ := http.NewRequest("GET", ts.URL+"/api/me", nil)
	req.Header.Set("Authorization", "Bearer "+signed.Token)
	resp, err := client.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	text := body(t, resp)
	if resp.StatusCode != http.StatusOK || !strings.Contains(text, `"username":"Rattle"`) || !strings.Contains(text, `"win_rate":0`) {
		t.Fatalf("me: %d %s", resp.StatusCode, text)
	}

	req, _ = http.NewRequest("POST", ts.URL+"/api/auth/logout", nil)
	req.Header.Set("Authorization", "Bearer "+signed.Token)
	resp, err = client.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	body(t, resp)
	if resp.StatusCode != http.StatusNoContent {
		t.Fatalf("logout: %d", resp.StatusCode)
	}
	req, _ = http.NewRequest("GET", ts.URL+"/api/me", nil)
	req.Header.Set("Authorization", "Bearer "+signed.Token)
	resp, err = client.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	body(t, resp)
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("me after logout: %d", resp.StatusCode)
	}
}

func TestDownloadsOffersWindowsAndLinuxOnly(t *testing.T) {
	ts, _, _ := newTestServer(t)
	resp := get(t, ts.Client(), ts.URL+"/downloads")
	text := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status %d", resp.StatusCode)
	}
	for _, want := range []string{"soldatreloaded-windows.zip", "soldatreloaded-linux.zip"} {
		if !strings.Contains(text, want) {
			t.Errorf("downloads page is missing %q", want)
		}
	}
	if strings.Contains(text, "soldatreloaded-macos.zip") || strings.Contains(text, `data-platform="macos"`) {
		t.Errorf("downloads page still offers macOS")
	}
}

func TestWebRegisterUsesCSRFAndCookie(t *testing.T) {
	ts, _, _ := newTestServer(t)
	jar, _ := cookiejar.New(nil)
	client := &http.Client{Jar: jar, CheckRedirect: func(req *http.Request, via []*http.Request) error {
		return http.ErrUseLastResponse
	}}
	resp := get(t, client, ts.URL+"/register")
	html := body(t, resp)
	csrf := regexp.MustCompile(`name="csrf" value="([^"]+)"`).FindStringSubmatch(html)
	if len(csrf) != 2 {
		t.Fatal("no csrf token in the register form")
	}
	form := url.Values{
		"csrf":     {csrf[1]},
		"username": {"WebPlayer"},
		"password": {"a long enough password"},
		"confirm":  {"a long enough password"},
	}
	resp, err := client.PostForm(ts.URL+"/register", form)
	if err != nil {
		t.Fatal(err)
	}
	body(t, resp)
	if resp.StatusCode != http.StatusSeeOther || resp.Header.Get("Location") != "/player/WebPlayer" {
		t.Fatalf("register post: %d %s", resp.StatusCode, resp.Header.Get("Location"))
	}
	resp = get(t, client, ts.URL+"/player/WebPlayer")
	text := body(t, resp)
	if resp.StatusCode != http.StatusOK || !strings.Contains(text, "WebPlayer") || !strings.Contains(text, "1000") {
		t.Fatalf("profile after register: %d", resp.StatusCode)
	}

	// Logging out without the CSRF field is refused.
	resp, err = client.PostForm(ts.URL+"/logout", url.Values{})
	if err != nil {
		t.Fatal(err)
	}
	body(t, resp)
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("logout without csrf: %d", resp.StatusCode)
	}
}

func TestLobbyHeartbeatAndList(t *testing.T) {
	ts, srv, _ := newTestServer(t)
	client := ts.Client()
	post := func(method, path string, v any) *http.Response {
		t.Helper()
		var buf bytes.Buffer
		if v != nil {
			_ = json.NewEncoder(&buf).Encode(v)
		}
		req, _ := http.NewRequest(method, ts.URL+path, &buf)
		req.Header.Set("Content-Type", "application/json")
		resp, err := client.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		return resp
	}
	resp := post("POST", "/v1/servers", map[string]any{"port": 23074, "address": "8.8.8.8"})
	text := body(t, resp)
	if resp.StatusCode != http.StatusOK || !strings.Contains(text, `"heartbeat_seconds":30`) {
		t.Fatalf("heartbeat: %d %s", resp.StatusCode, text)
	}
	resp = get(t, client, ts.URL+"/v1/servers.txt")
	if got := body(t, resp); got != "8.8.8.8:23074\n" {
		t.Fatalf("servers.txt: %q", got)
	}
	resp = post("DELETE", "/v1/servers", map[string]any{"port": 23074, "address": "8.8.8.8"})
	body(t, resp)
	if resp.StatusCode != http.StatusNoContent {
		t.Fatalf("goodbye: %d", resp.StatusCode)
	}
	resp = get(t, client, ts.URL+"/v1/servers.txt")
	body(t, resp)
	if got := body(t, get(t, client, ts.URL+"/v1/servers.txt")); got != "" {
		t.Fatalf("servers.txt after delete: %q", got)
	}
	// private addresses are refused
	resp = post("POST", "/v1/servers", map[string]any{"port": 23074, "address": "192.168.1.4"})
	body(t, resp)
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("private address: %d", resp.StatusCode)
	}
	// expiry
	resp = post("POST", "/v1/servers", map[string]any{"port": 23075, "address": "1.1.1.1"})
	body(t, resp)
	time.Sleep(220 * time.Millisecond)
	if got := srv.lobby.list(time.Now()); len(got) != 0 {
		t.Fatalf("expired server still listed: %+v", got)
	}
}

func registerAccount(t *testing.T, ts *httptest.Server, username, password string) authResponse {
	t.Helper()
	payload, _ := json.Marshal(credentials{Username: username, Password: password})
	resp, err := ts.Client().Post(ts.URL+"/api/auth/register", "application/json", bytes.NewReader(payload))
	if err != nil {
		t.Fatal(err)
	}
	text := body(t, resp)
	var out authResponse
	if err := json.Unmarshal([]byte(text), &out); err != nil {
		t.Fatalf("register %s: %v: %s", username, err, text)
	}
	if resp.StatusCode != http.StatusCreated || out.Token == "" {
		t.Fatalf("register %s: status %d: %s", username, resp.StatusCode, text)
	}
	return out
}

// seedDeathmatch writes two rounds: Alice 9/4 and Bob 4/2 in round 1, Alice 3/1 in
// round 2. Alice ends on 12 kills, 5 deaths and 2 maps; Bob on 4 kills, 2 deaths, 1 map.
func seedDeathmatch(t *testing.T, st *store.Store, aliceID, bobID int64) {
	t.Helper()
	exec := func(sql string, args ...any) {
		t.Helper()
		if _, err := st.DB().Exec(sql, args...); err != nil {
			t.Fatalf("seed deathmatch: %v", err)
		}
	}
	exec(`INSERT INTO deathmatch_rounds (id, map_name, started_at, ended_at, duration_seconds, reason)
		VALUES (1, 'Arena', 1800000000, 1800000300, 300, 'time')`)
	exec(`INSERT INTO deathmatch_stats (round_id, account_id, username, kills, deaths, damage_dealt, damage_taken, headshots, shots_fired, shots_hit)
		VALUES (1, ?, 'Alice', 9, 4, 700, 350, 3, 20, 10), (1, ?, 'Bob', 4, 2, 300, 400, 1, 15, 5)`,
		aliceID, bobID)
	exec(`INSERT INTO deathmatch_rounds (id, map_name, started_at, ended_at, duration_seconds, reason)
		VALUES (2, 'Jungle', 1800001000, 1800001240, 240, 'gather')`)
	exec(`INSERT INTO deathmatch_stats (round_id, account_id, username, kills, deaths)
		VALUES (2, ?, 'Alice', 3, 1)`, aliceID)
}

func TestAPIDeathmatchAndProfileDeathmatch(t *testing.T) {
	ts, _, st := newTestServer(t)
	client := ts.Client()

	// An empty board is still a JSON array, like /api/leaderboard.
	resp := get(t, client, ts.URL+"/api/deathmatch")
	text := body(t, resp)
	if resp.StatusCode != http.StatusOK || strings.TrimSpace(text) != `{"entries":[]}` {
		t.Fatalf("empty deathmatch API: %d %q", resp.StatusCode, text)
	}

	alice := registerAccount(t, ts, "Alice", "correct horse battery")
	bob := registerAccount(t, ts, "Bob", "correct horse battery")
	seedDeathmatch(t, st, alice.Account.ID, bob.Account.ID)

	resp = get(t, client, ts.URL+"/api/deathmatch")
	text = body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("deathmatch API: %d %s", resp.StatusCode, text)
	}
	var board struct {
		Entries []struct {
			Account store.Account `json:"account"`
			Kills   int           `json:"kills"`
			Deaths  int           `json:"deaths"`
			Rounds  int           `json:"rounds"`
			KDRatio float64       `json:"kd_ratio"`
		} `json:"entries"`
	}
	if err := json.Unmarshal([]byte(text), &board); err != nil {
		t.Fatalf("deathmatch API JSON: %v: %s", err, text)
	}
	if len(board.Entries) != 2 {
		t.Fatalf("entries: %d %s", len(board.Entries), text)
	}
	first, second := board.Entries[0], board.Entries[1]
	if first.Account.Username != "Alice" || first.Account.ID != alice.Account.ID ||
		first.Kills != 12 || first.Deaths != 5 || first.Rounds != 2 || first.KDRatio != 12.0/5.0 {
		t.Fatalf("first entry: %+v (%s)", first, text)
	}
	if second.Account.Username != "Bob" || second.Account.ID != bob.Account.ID ||
		second.Kills != 4 || second.Deaths != 2 || second.Rounds != 1 || second.KDRatio != 2 {
		t.Fatalf("second entry: %+v (%s)", second, text)
	}
	for _, want := range []string{
		`"entries":[{"account":{"id":`,
		`"username":"Alice"`,
		`"kills":12,"deaths":5,"rounds":2,"kd_ratio":2.4`,
		`"kills":4,"deaths":2,"rounds":1,"kd_ratio":2`,
	} {
		if !strings.Contains(text, want) {
			t.Fatalf("deathmatch JSON missing %q: %s", want, text)
		}
	}

	// /api/me carries the signed-in player's deathmatch career.
	meReq, _ := http.NewRequest("GET", ts.URL+"/api/me", nil)
	meReq.Header.Set("Authorization", "Bearer "+alice.Token)
	meResp, err := client.Do(meReq)
	if err != nil {
		t.Fatal(err)
	}
	meText := body(t, meResp)
	if meResp.StatusCode != http.StatusOK {
		t.Fatalf("me: %d %s", meResp.StatusCode, meText)
	}
	var me struct {
		Deathmatch store.DeathmatchStats `json:"deathmatch"`
	}
	if err := json.Unmarshal([]byte(meText), &me); err != nil {
		t.Fatalf("me JSON: %v: %s", err, meText)
	}
	if me.Deathmatch.Rounds != 2 || me.Deathmatch.Kills != 12 || me.Deathmatch.Deaths != 5 ||
		me.Deathmatch.KDRatio != 12.0/5.0 || me.Deathmatch.Headshots != 3 {
		t.Fatalf("me deathmatch: %+v (%s)", me.Deathmatch, meText)
	}
	if !strings.Contains(meText, `"deathmatch":{"rounds":2,"kills":12,"deaths":5,`) {
		t.Fatalf("me JSON has no deathmatch object: %s", meText)
	}

	// The public player API carries it too.
	resp = get(t, client, ts.URL+"/api/players/Alice")
	text = body(t, resp)
	if resp.StatusCode != http.StatusOK || !strings.Contains(text, `"deathmatch":{"rounds":2,"kills":12,"deaths":5,`) {
		t.Fatalf("player API deathmatch: %d %s", resp.StatusCode, text)
	}
}

func TestLeaderboardAndPlayerShowDeathmatch(t *testing.T) {
	ts, _, st := newTestServer(t)
	client := ts.Client()

	// Empty states: both headings render and the deathmatch table is replaced by its
	// empty state.
	resp := get(t, client, ts.URL+"/leaderboard")
	empty := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("empty leaderboard: %d", resp.StatusCode)
	}
	for _, want := range []string{"Gather leaderboard", "Deathmatch ranking", "No deathmatch rounds yet."} {
		if !strings.Contains(empty, want) {
			t.Errorf("empty leaderboard missing %q", want)
		}
	}

	alice := registerAccount(t, ts, "Alice", "correct horse battery")
	bob := registerAccount(t, ts, "Bob", "correct horse battery")
	registerAccount(t, ts, "Carol", "correct horse battery")
	seedDeathmatch(t, st, alice.Account.ID, bob.Account.ID)

	resp = get(t, client, ts.URL+"/leaderboard")
	text := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("leaderboard: %d", resp.StatusCode)
	}
	for _, want := range []string{"Gather leaderboard", "Deathmatch ranking", "Alice", "Bob", "2.40"} {
		if !strings.Contains(text, want) {
			t.Errorf("leaderboard missing %q", want)
		}
	}
	if strings.Contains(text, "No deathmatch rounds yet.") {
		t.Error("leaderboard still shows the empty deathmatch state")
	}
	// The deathmatch ranking sits below the gather ladder, ordered by kills.
	dm := text[strings.Index(text, "Deathmatch ranking"):]
	if !strings.Contains(dm, ">12<") || !strings.Contains(dm, ">4<") {
		t.Error("deathmatch ranking is missing kills")
	}
	if strings.Index(dm, "Alice") > strings.Index(dm, "Bob") {
		t.Error("deathmatch ranking is not ordered by kills")
	}

	// The player profile shows the deathmatch totals.
	resp = get(t, client, ts.URL+"/player/Alice")
	profile := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("player page: %d", resp.StatusCode)
	}
	for _, want := range []string{"Deathmatch", "2.40", "12 kills", "5 deaths"} {
		if !strings.Contains(profile, want) {
			t.Errorf("player page missing %q", want)
		}
	}
	if strings.Contains(profile, "No deathmatch rounds yet.") {
		t.Error("player page shows the empty deathmatch state for a player with rounds")
	}

	// A player with no deathmatch rounds gets the empty state instead.
	resp = get(t, client, ts.URL+"/player/Carol")
	carol := body(t, resp)
	if resp.StatusCode != http.StatusOK || !strings.Contains(carol, "No deathmatch rounds yet.") {
		t.Errorf("player page without rounds: %d", resp.StatusCode)
	}
}

// seedHonourMatch inserts completed gather #1 and four votes: Bob and Carol honour
// Alice, while Alice and Carol dishonour Bob. Alice ends on 2 honours and 0 dishonours
// (+2), Bob on 0 honours and 2 dishonours (-2), Carol on nothing (0).
func seedHonourMatch(t *testing.T, st *store.Store, aliceID, bobID, carolID int64) {
	t.Helper()
	exec := func(sql string, args ...any) {
		t.Helper()
		if _, err := st.DB().Exec(sql, args...); err != nil {
			t.Fatalf("seed honour: %v", err)
		}
	}
	exec(`INSERT INTO matches (id, started_at, ended_at, status, maps_played, winner_team) VALUES (1, 1800000000, 1800001800, 'completed', 2, 'alpha')`)
	exec(`INSERT INTO gather_honours (match_id, voter_account_id, target_account_id, kind, created_at) VALUES
		(1, ?, ?, 'honour', 1800001810),
		(1, ?, ?, 'honour', 1800001811),
		(1, ?, ?, 'dishonour', 1800001812),
		(1, ?, ?, 'dishonour', 1800001813)`,
		bobID, aliceID, carolID, aliceID, aliceID, bobID, carolID, bobID)
}

func TestHonourScoreOnLeaderboardProfileAndAPI(t *testing.T) {
	ts, _, st := newTestServer(t)
	client := ts.Client()
	alice := registerAccount(t, ts, "Alice", "correct horse battery")
	bob := registerAccount(t, ts, "Bob", "correct horse battery")
	carol := registerAccount(t, ts, "Carol", "correct horse battery")
	seedHonourMatch(t, st, alice.Account.ID, bob.Account.ID, carol.Account.ID)
	// Bob keeps the top MMR despite the worst honour score, so the gather ladder order
	// is still by MMR and not by honour.
	if _, err := st.DB().Exec(`UPDATE accounts SET mmr = 1300 WHERE id = ?`, bob.Account.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := st.DB().Exec(`UPDATE accounts SET mmr = 1200 WHERE id = ?`, alice.Account.ID); err != nil {
		t.Fatal(err)
	}

	// /api/leaderboard: the account objects carry honour, dishonour and net score.
	resp := get(t, client, ts.URL+"/api/leaderboard")
	text := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("leaderboard API: %d %s", resp.StatusCode, text)
	}
	var lb struct {
		Players []struct {
			Account store.Account `json:"account"`
		} `json:"players"`
	}
	if err := json.Unmarshal([]byte(text), &lb); err != nil {
		t.Fatalf("leaderboard API JSON: %v: %s", err, text)
	}
	if len(lb.Players) != 3 {
		t.Fatalf("leaderboard players: %d %s", len(lb.Players), text)
	}
	if lb.Players[0].Account.Username != "Bob" || lb.Players[0].Account.Honour != 0 ||
		lb.Players[0].Account.Dishonour != 2 || lb.Players[0].Account.HonourScore != -2 {
		t.Fatalf("leaderboard first account: %+v", lb.Players[0].Account)
	}
	if lb.Players[1].Account.Username != "Alice" || lb.Players[1].Account.Honour != 2 ||
		lb.Players[1].Account.Dishonour != 0 || lb.Players[1].Account.HonourScore != 2 {
		t.Fatalf("leaderboard second account: %+v", lb.Players[1].Account)
	}
	if lb.Players[2].Account.Username != "Carol" || lb.Players[2].Account.Honour != 0 ||
		lb.Players[2].Account.Dishonour != 0 || lb.Players[2].Account.HonourScore != 0 {
		t.Fatalf("leaderboard third account: %+v", lb.Players[2].Account)
	}
	for _, want := range []string{
		`"honour":2,"dishonour":0,"honour_score":2`,
		`"honour":0,"dishonour":2,"honour_score":-2`,
	} {
		if !strings.Contains(text, want) {
			t.Fatalf("leaderboard JSON missing %q: %s", want, text)
		}
	}

	// /api/me and /api/players/{username} carry the same fields through Account.
	meReq, _ := http.NewRequest("GET", ts.URL+"/api/me", nil)
	meReq.Header.Set("Authorization", "Bearer "+alice.Token)
	meResp, err := client.Do(meReq)
	if err != nil {
		t.Fatal(err)
	}
	meText := body(t, meResp)
	var me struct {
		Account store.Account `json:"account"`
	}
	if err := json.Unmarshal([]byte(meText), &me); err != nil {
		t.Fatalf("me JSON: %v: %s", err, meText)
	}
	if meResp.StatusCode != http.StatusOK || me.Account.Honour != 2 || me.Account.Dishonour != 0 || me.Account.HonourScore != 2 {
		t.Fatalf("me account honour: %d %+v", meResp.StatusCode, me.Account)
	}
	resp = get(t, client, ts.URL+"/api/players/Bob")
	playerText := body(t, resp)
	var player struct {
		Account store.Account `json:"account"`
	}
	if err := json.Unmarshal([]byte(playerText), &player); err != nil {
		t.Fatalf("player API JSON: %v: %s", err, playerText)
	}
	if resp.StatusCode != http.StatusOK || player.Account.Honour != 0 || player.Account.Dishonour != 2 || player.Account.HonourScore != -2 {
		t.Fatalf("player account honour: %d %+v", resp.StatusCode, player.Account)
	}

	// Deathmatch entries include the account fields too.
	seedDeathmatch(t, st, alice.Account.ID, bob.Account.ID)
	resp = get(t, client, ts.URL+"/api/deathmatch")
	dmText := body(t, resp)
	var dmBoard struct {
		Entries []struct {
			Account store.Account `json:"account"`
		} `json:"entries"`
	}
	if err := json.Unmarshal([]byte(dmText), &dmBoard); err != nil {
		t.Fatalf("deathmatch API JSON: %v: %s", err, dmText)
	}
	if resp.StatusCode != http.StatusOK || len(dmBoard.Entries) != 2 ||
		dmBoard.Entries[0].Account.HonourScore != 2 || dmBoard.Entries[1].Account.HonourScore != -2 {
		t.Fatalf("deathmatch account honour: %d %+v", resp.StatusCode, dmBoard.Entries)
	}

	// /leaderboard: an Honour column and note, with the MMR order untouched.
	resp = get(t, client, ts.URL+"/leaderboard")
	text = body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("leaderboard page: %d", resp.StatusCode)
	}
	dmAt := strings.Index(text, "Deathmatch ranking")
	if dmAt < 0 {
		t.Fatal("leaderboard page lost the deathmatch ranking")
	}
	gather := text[:dmAt]
	for _, want := range []string{
		`<th class="num">Honour</th>`,
		"honours received",
		"dishonours received",
		`<td class="num">2</td>`,
		`<td class="num">-2</td>`,
	} {
		if !strings.Contains(gather, want) {
			t.Errorf("gather leaderboard missing %q", want)
		}
	}
	bobAt := strings.Index(gather, `href="/player/Bob"`)
	aliceAt := strings.Index(gather, `href="/player/Alice"`)
	if bobAt < 0 || aliceAt < 0 || bobAt > aliceAt {
		t.Errorf("gather leaderboard is no longer ordered by MMR: bob=%d alice=%d", bobAt, aliceAt)
	}

	// The player profile shows honours received, dishonours received and the net score.
	resp = get(t, client, ts.URL+"/player/Alice")
	profile := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("Alice page: %d", resp.StatusCode)
	}
	for _, want := range []string{
		"<dt>Honours received</dt><dd>2</dd>",
		"<dt>Dishonours received</dt><dd>0</dd>",
		"<dt>Honour score</dt><dd>2</dd>",
		"honours received minus dishonours received",
	} {
		if !strings.Contains(profile, want) {
			t.Errorf("Alice page missing %q", want)
		}
	}
	resp = get(t, client, ts.URL+"/player/Bob")
	bobText := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("Bob page: %d", resp.StatusCode)
	}
	for _, want := range []string{
		"<dt>Honours received</dt><dd>0</dd>",
		"<dt>Dishonours received</dt><dd>2</dd>",
		"<dt>Honour score</dt><dd>-2</dd>",
	} {
		if !strings.Contains(bobText, want) {
			t.Errorf("Bob page missing %q", want)
		}
	}
}

func TestRoadmapPageContentAndNav(t *testing.T) {
	ts, _, _ := newTestServer(t)
	client := ts.Client()

	// Every page has the Roadmap link in the header navigation and the footer.
	resp := get(t, client, ts.URL+"/")
	home := body(t, resp)
	if got := strings.Count(home, `href="/roadmap"`); got != 2 {
		t.Errorf("home page has %d Roadmap links, want nav and footer", got)
	}

	resp = get(t, client, ts.URL+"/roadmap")
	text := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("roadmap status: %d", resp.StatusCode)
	}
	if strings.Contains(text, "{{") || strings.Contains(text, "%!") {
		t.Fatal("roadmap page has unfinished template output")
	}
	for _, want := range []string{
		"<title>Roadmap — Soldat Reloaded</title>",
		`<a href="/roadmap" aria-current="page">Roadmap</a>`,
		"<h1>Roadmap</h1>",
	} {
		if !strings.Contains(text, want) {
			t.Errorf("roadmap page missing %q", want)
		}
	}
	// Groups appear in priority order.
	last := -1
	for _, marker := range []string{`id="next"`, `id="shipped"`, `id="planned"`, `id="needs-insights"`, `id="last"`} {
		at := strings.Index(text, marker)
		if at < 0 {
			t.Fatalf("roadmap missing group %s", marker)
		}
		if at < last {
			t.Fatalf("roadmap group %s is out of order", marker)
		}
		last = at
	}
	// Every requested item is present, with its status and player-facing details.
	for _, want := range []string{
		"Run mode in the waiting room", "Climb mode in the waiting room",
		"Playable alone", "last priority", "needs design insights", "leaderboard",
		"Factions, clans and friends", "Communists", "Fascists", "in-game chat",
		"Clan gather 3v3", "CLAN GATHER", "clan-vs-clan",
		"Friend parties in the public gather", "public gather", "at most two friend parties",
		"JOIN FRIEND QUEUE", "JOIN CLAN QUEUE", "JOIN PUBLIC GATHER",
		"JOIN PUBLIC GATHER sits first/top", "in the in-game Gather tab (Esc → Settings → Gather)", "waiting-room mini-games",
		"effective damage", "no overkill", "M79/LAW still one-shot a 150-health soldier", "weapon damage is unchanged",
		"numbered maps", "1–9/0 hotkeys", "10-second map-start countdown", "MAP STARTS IN N",
		"top-centre gather score box",
		"Profile customization", "picture", "hobbies", "gender", "LGBTQIA+ friendly",
		"Player pause commands", "!p", "!up", "Only the pauser can unpause",
		"auto-unpauses after 45 seconds", "45-second auto-unpause in v0.39.0", "map-start countdown",
		"Admin panel", "soldat.c0ns.gripe/adminpanel", "ban players", "administer accounts",
		"Rope and shuriken in gathers", "Boots: Rope", "shuriken remains allowed in gathers", "Next",
		"New weapons", "homing missile", "land mines", "community-driven weapons",
		"Pet mode in the gather queue", "choose a pet", "build it a house", "pet it", "food", "Other players",
		"Dragonflies mode", "ctf_run", "gostek rides above",
		"Street Fighter 3 mode", "SSF3", "1v1 waiting-room mini-game", "JOIN DEATHMATCH", "combos", "Ryu", "Ken", "Blanka", "Dhalsim", "Soldat gosteks", "leaderboard",
		"no jet fuel", "jet button is a movement trigger", "full/half/aborted/side/back jumps",
		"rolls/jet rolls/hard rolls/glide rolls/inverse rolls", "backflips (mini/late/reverse)",
		"cannonballs (inverse/semi/reverse/backjump/chained)", "prone superman glide",
		"kickjump on slopes, incline roll, polycatch, ice slides, wall climbing",
		"secondary power", "2x bigger arena", "WASD motions + Light/Heavy trigger specials",
		"assets/data/ssf3/background.png", "1926×686", "beach huts, tree, people and wooden deck",
		"full-height, cover-cropped and horizontally centred", "deck/feet line on the fighter floor",
		"always this image, independent of the waiting-room map", "v0.40 Ash-centre render was removed",
		"SSF3</strong> section in Settings → Keybinds", "the mouse aims your fighter",
		"LMB light, RMB jet, MMB secondary, Mouse4 heavy, Mouse5 block, X prone",
		"PRACTICE", "STOP PRACTICE", "Training Dummy", "no rating or stats",
		"no round timer, KO resets and practice continues",
		"real challenger ends practice and starts a rated match",
		"inside the SSF3 overlay", "four-fighter picker", "secondary to the public gather queue",
		"2 or more players", "always-visible mini-game bar", "PUBLIC GATHER QUEUE X/6 · N left",
		"JOIN DEATHMATCH", "JOIN SSF3", "GATHER MENU", "queue strip", "Leave SSF3 is a forfeit during a rated fight",
		"Escape menu can leave either mini-game", "mini-game UX",
		"In-game Social page", "Clan and faction stats", "/clans", "/factions",
		"In-game voice chat", "lobby", "waiting room", "deathmatch", "team games", "only your teammates",
		"Push-to-talk", "+voice", "<code>n</code> by default",
		"Live in v0.37.0", "Live in v0.38.0", "v0.39.0", "v0.39.1", "v0.40.0", "v0.41.0",
		"Wire 25: v0.40.0 and older clients must update",
		"Honour system", "post-gather honour and dishonour", "separate honour score", "Shipped",
		"Post-gather stats screen", "team and player stats",
		"MVP selection", "formula", "Live in v0.35.0",
	} {
		if !strings.Contains(text, want) {
			t.Errorf("roadmap missing %q", want)
		}
	}
	// The waiting-room solo modes sit in the needs-insights group.
	insights := text[strings.Index(text, `id="needs-insights"`):strings.Index(text, `id="last"`)]
	for _, want := range []string{"Run mode in the waiting room", "Climb mode in the waiting room", "Playable alone · last priority."} {
		if !strings.Contains(insights, want) {
			t.Errorf("needs-insights group missing %q", want)
		}
	}
	// Nothing is queued in Next right now; the shipped work follows.
	next := text[strings.Index(text, `id="next"`):strings.Index(text, `id="shipped"`)]
	if !strings.Contains(next, "Nothing new is queued") || strings.Contains(next, "roadmap-card") {
		t.Error("Next group should be empty and say nothing is queued")
	}
	shipped := text[strings.Index(text, `id="shipped"`):strings.Index(text, `id="planned"`)]
	for _, want := range []string{
		"Honour system", "Post-gather stats screen", "MVP selection",
		"Factions, clans and friends", "Clan gather 3v3", "Friend parties in the public gather",
		"JOIN FRIEND QUEUE", "JOIN CLAN QUEUE", "JOIN PUBLIC GATHER",
		"JOIN PUBLIC GATHER sits first/top", "in the in-game Gather tab (Esc → Settings → Gather)", "waiting-room mini-games",
		"effective damage", "no overkill", "M79/LAW still one-shot a 150-health soldier", "weapon damage is unchanged",
		"numbered maps", "1–9/0 hotkeys", "10-second map-start countdown", "MAP STARTS IN N",
		"top-centre gather score box",
		"Profile customization", "Player pause commands", "In-game Social page", "Clan and faction stats",
		"auto-unpauses after 45 seconds", "45-second auto-unpause in v0.39.0", "map-start countdown",
		"In-game voice chat", "Push-to-talk", "+voice", "only your teammates",
		"Street Fighter 3 mode", "SSF3", "JOIN DEATHMATCH", "Ryu", "Ken", "Blanka", "Dhalsim", "Soldat gosteks",
		"no jet fuel", "jet button is a movement trigger", "full/half/aborted/side/back jumps",
		"rolls/jet rolls/hard rolls/glide rolls/inverse rolls", "backflips (mini/late/reverse)",
		"cannonballs (inverse/semi/reverse/backjump/chained)", "prone superman glide",
		"kickjump on slopes, incline roll, polycatch, ice slides, wall climbing",
		"secondary power", "2x bigger arena", "WASD motions + Light/Heavy trigger specials",
		"assets/data/ssf3/background.png", "1926×686", "beach huts, tree, people and wooden deck",
		"full-height, cover-cropped and horizontally centred", "deck/feet line on the fighter floor",
		"always this image, independent of the waiting-room map", "v0.40 Ash-centre render was removed",
		"SSF3</strong> section in Settings → Keybinds", "the mouse aims your fighter",
		"LMB light, RMB jet, MMB secondary, Mouse4 heavy, Mouse5 block, X prone",
		"PRACTICE", "STOP PRACTICE", "Training Dummy", "no rating or stats",
		"no round timer, KO resets and practice continues",
		"real challenger ends practice and starts a rated match",
		"inside the SSF3 overlay", "four-fighter picker", "secondary to the public gather queue",
		"2 or more players", "always-visible mini-game bar", "PUBLIC GATHER QUEUE X/6 · N left",
		"JOIN DEATHMATCH", "JOIN SSF3", "GATHER MENU", "queue strip", "Leave SSF3 is a forfeit during a rated fight",
		"Escape menu can leave either mini-game",
		"Rope and shuriken in gathers", "Boots: Rope", "shuriken remains allowed in gathers",
		"Live in v0.37.0", "Live in v0.38.0", "v0.39.0", "v0.39.1", "v0.40.0", "v0.41.0",
		"Wire 25: v0.40.0 and older clients must update",
	} {
		if !strings.Contains(shipped, want) {
			t.Errorf("shipped group missing %q", want)
		}
	}
	// The remaining requested features sit in Planned with their own badges.
	planned := text[strings.Index(text, `id="planned"`):strings.Index(text, `id="needs-insights"`)]
	for _, want := range []string{
		"Admin panel", "New weapons",
	} {
		if !strings.Contains(planned, want) {
			t.Errorf("planned group missing %q", want)
		}
	}
	// Voice chat and SSF3 have shipped; they no longer sit in Planned or Last.
	for _, moved := range []string{"In-game voice chat", "Street Fighter 3 mode"} {
		if strings.Contains(planned, moved) {
			t.Errorf("planned group still lists shipped item %q", moved)
		}
	}
	lastGroup := text[strings.Index(text, `id="last"`):]
	for _, want := range []string{"Pet mode in the gather queue", "Dragonflies mode", "ctf_run", "gostek rides above", "One of the last additions.", "Last on the roadmap."} {
		if !strings.Contains(lastGroup, want) {
			t.Errorf("last group missing %q", want)
		}
	}
	for _, moved := range []string{"Street Fighter 3 mode", "In-game voice chat"} {
		if strings.Contains(lastGroup, moved) {
			t.Errorf("last group still lists shipped item %q", moved)
		}
	}
	for _, stale := range []string{
		"v0.36.0 clients must update", "FIND GATHER", "FIND PUBLIC GATHER",
		"PLAY WITH FRIENDS", "QUEUE PANEL", "HIDE QUEUE", "First to add", "enabled in gathers",
		"capped at 50 damage", "50-damage cap", "no longer one-shot", "three capped hits",
		"uncapped", "150 HP cap",
		"zoomed-in centre of the current real Soldat map", "2.2×", "zoomed real-map centre",
		"Ash joins the deathmatch pool", "Wire 23: v0.37.x clients must update",
		"Leave SSF3 is a forfeit during a fight",
		"Soldat movement without jet", "momentum running", "cannonballs/inverse cannonballs",
		"Ash-centre real-map playfield", "ash_center.png", "ctf_Ash.polywonks",
		"render_ssf3_ash.py", "1600×1200", "ground at about 79%", "always Ash centre",
		"WASD motions + mouse buttons trigger the specials", "RMB heavy", "Mouse4 block",
		"LMB light/primary + J", "Wire 24: v0.39.1 and older clients must update",
		"Wire 24", "v0.39.1 and older clients",
	} {
		if strings.Contains(text, stale) {
			t.Errorf("roadmap still contains stale text %q", stale)
		}
	}
	for _, badge := range []string{"status-shipped", "status-planned", "status-insights", "status-last"} {
		if !strings.Contains(text, badge) {
			t.Errorf("roadmap has no %s badge", badge)
		}
	}
	if strings.Contains(text, "status-next") {
		t.Error("roadmap still has a Next item badge")
	}
}

func TestTutorialSSF3Content(t *testing.T) {
	ts, _, _ := newTestServer(t)
	client := ts.Client()

	resp := get(t, client, ts.URL+"/tutorial")
	text := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("tutorial status: %d", resp.StatusCode)
	}
	if strings.Contains(text, "{{") || strings.Contains(text, "%!") {
		t.Fatal("tutorial page has unfinished template output")
	}
	for _, want := range []string{
		"This release is v0.41.0 and uses wire version 25",
		"v0.40.0 and older clients cannot join and must update",
		"jet-driven movement",
		"no jet fuel",
		"jet button is a movement trigger",
		"LMB light, RMB jet, MMB secondary, Mouse4 heavy, Mouse5 block, X prone",
		"SSF3 fighting in the waiting room",
		"first/top action",
		"sits first/top on both",
		"JOIN PUBLIC GATHER",
		"JOIN FRIEND QUEUE",
		"JOIN CLAN QUEUE",
		"automatically queues the public gather",
		"Esc → Settings → Gather",
		"in-game Gather tab",
		"INVITE FRIENDS · x/3",
		"INVITE CLAN MEMBERS · x/3",
		"Mini-games while the queue fills",
		"secondary to the gather queue",
		"always-visible mini-game bar",
		"mini-game bar",
		"GATHER MENU",
		"PUBLIC GATHER QUEUE X/6 · N left",
		"MINI-GAME · WAITING ROOM",
		"MINI-GAME · DEATHMATCH · &lt;map&gt; · N PLAYERS",
		"MINI-GAME · PUBLIC GATHER QUEUE 3/6 · 3 left · you're in · gather at 6 ends SSF3",
		"primary special", "secondary power", "custom fighter",
		"JOIN DEATHMATCH",
		"JOIN SSF3",
		"Leave deathmatch",
		"Leave SSF3",
		"Leave SSF3 (forfeit)",
		"2 or more players",
		"no player cap",
		"chat over the overlay",
		"effective damage",
		"no overkill",
		"counts 130",
		"counts 150",
		"counts 20",
		"150-health",
		"restored normal M79/LAW one-shot gameplay",
		"M79",
		"LAW",
		"one-shot",
		"How are damage stats counted?",
		"Boots: Rope",
		"boots row",
		"shuriken secondary is available",
		"MAP STARTS IN N",
		"GET READY",
		"10-second",
		"map picker",
		"number badge",
		"press <kbd>1</kbd>",
		"keypad",
		"in-game pointer",
		"top-centre gather score box",
		"auto-unpauses after 45 seconds",
		"45-second",
		"SSF3 keybinds and mouse aim",
		"Settings → Keybinds → SSF3",
		"LMB",
		"RMB",
		"MMB",
		"Mouse4",
		"mouse aims your fighter",
		"WASD/arrows",
		"six small maps",
		"Ash",
		"Soldat movement",
		"roll",
		"cannonball",
		"inverse cannonball",
		"INVERSE",
		"Secondary powers",
		"<kbd>U</kbd>",
		"Shoryuken", "Hadouken", "Rolling Attack", "Yoga Flame",
		"three-second cooldown",
		"POWER",
		"0 to 2000",
		"2x bigger arena",
		"full/half/aborted/side/back jumps",
		"jet roll", "hard roll", "glide roll", "inverse roll",
		"mini backflip", "reverse backflip",
		"semi-cannonball", "reverse cannonball", "backjump cannonball", "chain",
		"superman", "prone",
		"kickjump on slopes, incline roll, polycatch, ice slides and wall climbing",
		"assets/data/ssf3/background.png",
		"1926×686",
		"beach huts, large tree, people and wooden deck",
		"full-height, cover-cropped and horizontally centred",
		"deck/feet line",
		"about 505 of the image's 686 pixels",
		"SSF3_GROUND_Y",
		"about 520 view units",
		"always this image, independent of the waiting-room/deathmatch map",
		"The v0.40 Ash-centre render and its source/generator were removed",
		"warm and cool glows",
		"PRACTICE",
		"STOP PRACTICE",
		"Training Dummy",
		"PRACTICE · training dummy · no rating",
		"no round timer and no round or match end",
		"KO resets both fighters",
		"real player joins while you practise",
		"unrated",
		"How does SSF3 practice work?",
		"v0.40.0 added SSF3 solo practice",
		"v0.40.0 and older clients must update",
		"v0.38.0 added Soldat movement",
		"v0.39.0 added the numbered map picker",
		"Nothing new is queued for the next release",
	} {
		if !strings.Contains(text, want) {
			t.Errorf("tutorial missing %q", want)
		}
	}
	for _, stale := range []string{
		"wire version 22",
		"v0.36.0 clients",
		"This release is v0.37.0",
		"This release is v0.38.0",
		"This release is v0.39.0",
		"This release is v0.39.1",
		"This release is v0.40.0",
		"Not yet. In-game voice chat",
		"It needs two players.",
		"Connect to the gather server from the Gather page in the client.",
		"FIND GATHER",
		"FIND PUBLIC GATHER",
		"PLAY WITH FRIENDS",
		"QUEUE PANEL",
		"HIDE QUEUE",
		"GATHER QUEUE 3/6 · you're in",
		"five small maps",
		"tinted full-screen backdrop",
		"second power on <kbd>U</kbd>",
		"Down, Forward + Light (J)",
		"v0.38.0 adds Soldat movement",
		"50 damage",
		"capped at 50",
		"three capped hits",
		"uncapped",
		"150 HP cap",
		"Why didn't my M79 or LAW one-shot?",
		"v0.39.0 adds the 50-damage gather cap",
		"zoomed-in centre of the current real Soldat map",
		"tinted dark with warm and cool glows",
		"with no new assets",
		"Soldat movement without jet", "No jets ·",
		"RMB heavy", "Heavy RMB", "RMB/K", "Heavy (RMB", "Mouse4 block", "Block Mouse4",
		"Crouch / roll / cannon",
		"Ash-centre real-map playfield", "ash_center.png", "ctf_Ash", "render_ssf3_ash.py",
		"1600×1200", "79% of the height", "always Ash centre", "zoomed-in centre",
		"v0.39.1 and older clients",
		"wire version 24", "VERSION 24",
	} {
		if strings.Contains(text, stale) {
			t.Errorf("tutorial still contains stale text %q", stale)
		}
	}
}
