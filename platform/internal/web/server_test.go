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
