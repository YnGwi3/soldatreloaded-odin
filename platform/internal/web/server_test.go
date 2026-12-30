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
	return newTestServerWithConfig(t, nil)
}

// newTestServerWithConfig is newTestServer with a hook to adjust the server config
// before New runs: the admin tests set an admin password hash this way.
func newTestServerWithConfig(t *testing.T, configure func(*Config)) (*httptest.Server, *Server, *store.Store) {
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
	if configure != nil {
		configure(&cfg)
	}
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
		{"/guide", "Enter the game, join the queue, play while you wait"},
		{"/guide?lang=es", "Entra al juego, únete a la cola y juega mientras esperas"},
		{"/guide?lang=ja", "ゲームに入ってキューに並び、待つ間にデスマッチを楽しむ"},
		{"/tutorial", "How to play Soldat Reloaded gathers"},
		{"/tutorial", "quick start guide"},
		{"/downloads", "quick start guide"},
		{"/leaderboard", "Leaderboards"},
		{"/leaderboard/ctf-gather", "Gather"},
		{"/leaderboard/dm", "Deathmatch"},
		{"/leaderboard/run-mode", "run-mode"},
		{"/leaderboard/rope-mode", "rope-mode"},
		{"/leaderboard/ssm", "Super Soldat Mates"},
		{"/gathers", "Completed gathers"},
		{"/stats", "Weapon and map stats"},
		{"/downloads", "https://github.com/example/soldat/releases/latest/download/soldatreloaded-linux.zip"},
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

func TestGuidePage(t *testing.T) {
	ts, _, _ := newTestServer(t)
	client := ts.Client()
	headings := map[string]struct {
		lang, heading, eyebrow string
	}{
		"en": {"en", "Enter the game, join the queue, play while you wait", "Quick start guide"},
		"es": {"es", "Entra al juego, únete a la cola y juega mientras esperas", "Guía rápida"},
		"ja": {"ja", "ゲームに入ってキューに並び、待つ間にデスマッチを楽しむ", "クイックスタートガイド"},
	}
	images := []string{
		"/static/guide/step1-gather-page.png",
		"/static/guide/step2-gather-queue.png",
		"/static/guide/step3-deathmatch.png",
		"/static/guide/step3-queue-bar.png",
		"/static/guide/discord-testing.png",
	}
	for lang, want := range headings {
		resp := get(t, client, ts.URL+"/guide?lang="+lang)
		text := body(t, resp)
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("guide %s: status %d", lang, resp.StatusCode)
		}
		if !strings.Contains(text, `<html lang="`+want.lang+`">`) {
			t.Errorf("guide %s: html lang is not %s", lang, want.lang)
		}
		for _, snippet := range []string{want.heading, want.eyebrow, `href="/guide?lang=en"`, `href="/guide?lang=es"`, `href="/guide?lang=ja"`, `aria-current="page"`} {
			if !strings.Contains(text, snippet) {
				t.Errorf("guide %s: missing %q", lang, snippet)
			}
		}
		for _, img := range images {
			if !strings.Contains(text, `src="`+img+`"`) {
				t.Errorf("guide %s: missing image %s", lang, img)
			}
			if !strings.Contains(text, `href="`+img+`"`) {
				t.Errorf("guide %s: image %s is not click-to-zoom", lang, img)
			}
		}
		if strings.Contains(text, "{{") || strings.Contains(text, "%!") {
			t.Errorf("guide %s: template output looks unfinished", lang)
		}
	}
	// No ?lang and no preference: English.
	text := body(t, get(t, client, ts.URL+"/guide"))
	if !strings.Contains(text, `<html lang="en">`) || !strings.Contains(text, headings["en"].heading) {
		t.Errorf("guide default language is not English")
	}
	// Accept-Language picks Spanish and Japanese when ?lang is absent.
	for header, lang := range map[string]string{
		"es-MX,es;q=0.9,en;q=0.8": "es",
		"ja-JP,ja;q=0.9":          "ja",
		"fr-FR,fr;q=0.9":          "en",
	} {
		req, err := http.NewRequest("GET", ts.URL+"/guide", nil)
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("Accept-Language", header)
		resp, err := client.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		text := body(t, resp)
		if !strings.Contains(text, `<html lang="`+lang+`">`) || !strings.Contains(text, headings[lang].heading) {
			t.Errorf("Accept-Language %q: want %s, got lang %s", header, lang, lang)
		}
	}
	// The screenshots are embedded and served.
	for _, img := range images {
		resp := get(t, client, ts.URL+img)
		data := body(t, resp)
		if resp.StatusCode != http.StatusOK || !strings.HasPrefix(data, "\x89PNG") {
			t.Errorf("%s: status %d, not a PNG", img, resp.StatusCode)
		}
	}
	// The existing site surfaces the guide, including from the Discord-linked tutorial.
	for _, path := range []string{"/tutorial", "/downloads"} {
		if text := body(t, get(t, client, ts.URL+path)); !strings.Contains(text, `href="/guide"`) {
			t.Errorf("%s: no link to /guide", path)
		}
	}
}

func TestMapPoolConfigurationAndDescriptions(t *testing.T) {
	pool := mapPool()
	classic := classicPool()
	if len(pool) != 45 {
		t.Fatalf("map pool has %d maps, want 45", len(pool))
	}
	if len(classic) != 10 {
		t.Fatalf("classic pool has %d maps, want 10", len(classic))
	}
	if len(rotatingPool()) != 35 {
		t.Fatalf("rotating pool has %d maps, want 35", len(rotatingPool()))
	}
	removed := []string{
		"ctf_Crucifix", "ctf_Equinox", "ctf_Kampf", "ctf_Lanubya", "ctf_Laos",
		"ctf_Maya", "ctf_Mayapan", "ctf_MFM", "ctf_Raspberry", "ctf_Ruins",
	}
	for _, file := range removed {
		for _, m := range pool {
			if m.File == file {
				t.Errorf("removed map %s is still in the pool", file)
			}
		}
	}
	for _, m := range pool {
		if strings.TrimSpace(m.Blurb) == "" || m.Blurb == "In the rotating gather pool." {
			t.Errorf("map %s has no description", m.File)
		}
	}
	classicHasBlade := false
	for _, m := range classic {
		if m.File == "ctf_Blade" {
			classicHasBlade = true
		}
	}
	if !classicHasBlade {
		t.Error("Blade is not in the ten fixed classic maps")
	}
	seenNew := map[string]bool{}
	mintMentalHealth := false
	for _, m := range pool {
		if m.File == "ctf_Chispas" || m.File == "ctf_redshep" {
			seenNew[m.File] = true
		}
		if m.File == "ctf_Mint" && strings.Contains(m.Blurb, "mental health") && !strings.Contains(m.Blurb, "In memory of Nico") {
			mintMentalHealth = true
		}
	}
	if !seenNew["ctf_Chispas"] || !seenNew["ctf_redshep"] {
		t.Error("the new maps ctf_Chispas and ctf_redshep are not both in the pool")
	}
	if !mintMentalHealth {
		t.Error("Mint's description is missing the mental health message or still carries the Nico memorial")
	}

	ts, _, _ := newTestServer(t)
	client := ts.Client()
	home := body(t, get(t, client, ts.URL+"/"))
	for _, want := range []string{
		"Ten classic maps, plus five random picks",
		`href="/tutorial#maps"`,
		"the ten classic maps plus five drawn at random",
	} {
		if !strings.Contains(home, want) {
			t.Errorf("home page missing %q", want)
		}
	}
	if got := strings.Count(home, `<article class="map-card">`); got != 10 {
		t.Errorf("home page shows %d map cards, want the 10 classic maps", got)
	}
	for _, m := range removed {
		if strings.Contains(home, mapDisplayName(m)) {
			t.Errorf("home page mentions removed map %s", m)
		}
	}
	tutorial := body(t, get(t, client, ts.URL+"/tutorial"))
	if got := strings.Count(tutorial, `<div class="map-row">`); got != len(pool) {
		t.Errorf("tutorial shows %d map descriptions, want %d", got, len(pool))
	}
	for _, m := range pool {
		if !strings.Contains(tutorial, "<h3>"+m.Name+"</h3>") {
			t.Errorf("tutorial is missing the description for %s", m.Name)
		}
	}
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

	// Empty states: the deathmatch tab renders its heading and the table is replaced by
	// its empty state.
	resp := get(t, client, ts.URL+"/leaderboard/dm")
	empty := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("empty deathmatch leaderboard: %d", resp.StatusCode)
	}
	for _, want := range []string{"Leaderboards", "Deathmatch", "No deathmatch rounds yet."} {
		if !strings.Contains(empty, want) {
			t.Errorf("empty deathmatch leaderboard missing %q", want)
		}
	}

	alice := registerAccount(t, ts, "Alice", "correct horse battery")
	bob := registerAccount(t, ts, "Bob", "correct horse battery")
	registerAccount(t, ts, "Carol", "correct horse battery")
	seedDeathmatch(t, st, alice.Account.ID, bob.Account.ID)

	resp = get(t, client, ts.URL+"/leaderboard/dm")
	text := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("deathmatch leaderboard: %d", resp.StatusCode)
	}
	for _, want := range []string{"Leaderboards", "Deathmatch", "Alice", "Bob", "2.40"} {
		if !strings.Contains(text, want) {
			t.Errorf("deathmatch leaderboard missing %q", want)
		}
	}
	if strings.Contains(text, "No deathmatch rounds yet.") {
		t.Error("deathmatch leaderboard still shows the empty state")
	}
	// The deathmatch ranking is ordered by kills.
	dm := text[strings.Index(text, `id="deathmatch"`):]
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
	exec(`INSERT INTO match_players (match_id, account_id, username, team, captain, mmr_before) VALUES
		(1, ?, 'Alice', 'alpha', 1, 1000),
		(1, ?, 'Bob', 'bravo', 1, 1000),
		(1, ?, 'Carol', 'alpha', 0, 1000)`, aliceID, bobID, carolID)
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
	gather := text[strings.Index(text, `id="gather"`):]
	for _, want := range []string{
		`<th class="num">Honour</th>`,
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

func TestTutorialSSMContent(t *testing.T) {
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
		"This development tree uses wire version 58",
		"older clients cannot join and must update",
		"Super Soldat Mates on its own server",
		"JOIN MATES",
		"first/top action",
		"sits first/top on both",
		"JOIN PUBLIC GATHER",
		"JOIN FRIEND QUEUE",
		"JOIN CLAN QUEUE",
		"automatically queues the public gather",
		"Esc → Settings → Gather",
		"in-game Gather tab",
		"Waiting games while the queue fills",
		"secondary to the gather queue",
		"always-visible mini-game bar",
		"mini-game bar",
		"GATHER MENU",
		"PUBLIC GATHER QUEUE X/6 · N left",
		"GATHER QUEUE",
		"up to six fighters", "three stocks", "1:30", "Peach's Castle", "Sector Z", "Dream Land",
		"Hyrule Castle", "Planet Zebes", "Saffron City", "five seconds", "parachute", "five-second spawn shield", "ragdoll",
		"USSOCOM", "LAW", "Chainsaw", "Knife", "Shuriken", "Lightsaber", "triple effective melee reach",
		"AK-74", "Desert Eagles", "Ruger 77", "Barrett", "most points", "1.2× gravity", "own selected gostek",
		"Berserk", "Predator", "0.5 seconds", "2-second cooldown", "0.25× its previous rendered size",
		"1–3 simple AI bots", "offline", "separate from gather MMR",
		"JOIN DEATHMATCH",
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
		"<strong>Movement</strong> section",
		"<strong>Jets</strong>",
		"<strong>Rope</strong>",
		"hovering it explains its damage and deflection",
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
		"mouse aims your fighter",
		"WASD/arrows",
		"Ash",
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
		"Ash-centre real-map playfield", "ash_center.png", "ctf_Ash", "render_ssm_ash.py",
		"1600×1200", "79% of the height", "always Ash centre", "zoomed-in centre",
		"v0.39.1 and older clients",
		"wire version 24", "VERSION 24",
		"Vest (half damage taken", "Berserk/Vest/Predator",
	} {
		if strings.Contains(text, stale) {
			t.Errorf("tutorial still contains stale text %q", stale)
		}
	}
}

func TestRemovedTabsRedirectAndLeaderboardsInline(t *testing.T) {
	ts, _, _ := newTestServer(t)
	client := ts.Client()
	resp := get(t, client, ts.URL+"/")
	home := body(t, resp)
	for _, removed := range []string{`href="/roadmap"`, `href="/servers"`, `href="/factions"`, `href="/ssm"`, `href="/super-soldat-mates"`} {
		if strings.Contains(home, removed) {
			t.Errorf("home page still has removed tab link %q", removed)
		}
	}
	for path, want := range map[string]string{
		"/roadmap":            "/",
		"/servers":            "/tutorial",
		"/factions":           "/clans",
		"/ssm":                "/leaderboard/ssm",
		"/super-soldat-mates": "/leaderboard/ssm",
	} {
		resp := get(t, client, ts.URL+path)
		if resp.StatusCode != http.StatusOK {
			t.Errorf("%s redirect led to status %d", path, resp.StatusCode)
		}
		if resp.Request == nil || resp.Request.URL.Path != want {
			t.Errorf("%s redirected to %v, want %s", path, resp.Request.URL, want)
		}
	}
	resp = get(t, client, ts.URL+"/leaderboard")
	lb := body(t, resp)
	for _, want := range []string{"<h1>Leaderboards</h1>", "<h2>Gather</h2>", ">ctf-gather</a>", ">dm</a>", ">run-mode</a>", ">rope-mode</a>", ">ssm</a>"} {
		if !strings.Contains(lb, want) {
			t.Errorf("leaderboard missing %q", want)
		}
	}
	for _, gone := range []string{"<h2>Deathmatch</h2>", "<h2>Super Soldat Mates</h2>"} {
		if strings.Contains(lb, gone) {
			t.Errorf("default leaderboard should show only ctf-gather, found %q", gone)
		}
	}
}
