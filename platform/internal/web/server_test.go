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
