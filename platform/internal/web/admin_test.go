package web

import (
	"context"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strconv"
	"strings"
	"testing"
	"time"

	"soldatreloaded/platform/internal/auth"
	"soldatreloaded/platform/internal/store"
)

const adminTestPassword = "correct horse battery staple admin test"

func newAdminTestServer(t *testing.T) (*httptest.Server, *Server, *store.Store, string) {
	t.Helper()
	hash, err := auth.HashPassword(adminTestPassword)
	if err != nil {
		t.Fatal(err)
	}
	ts, srv, st := newTestServerWithConfig(t, func(cfg *Config) {
		cfg.AdminPasswordHash = hash
		cfg.AdminSessionTTL = time.Hour
	})
	return ts, srv, st, adminTestPassword
}

// adminLogin signs client in through the admin form and returns the raw admin cookie
// from the Set-Cookie header (the cookie jar drops HttpOnly/SameSite flags).
func adminLogin(t *testing.T, ts *httptest.Server, client *http.Client, password string) *http.Cookie {
	t.Helper()
	resp := get(t, client, ts.URL+"/admin/login")
	page := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /admin/login: status %d: %s", resp.StatusCode, page)
	}
	m := csrfField.FindStringSubmatch(page)
	if len(m) != 2 {
		t.Fatalf("admin login page has no csrf field")
	}
	resp, err := client.PostForm(ts.URL+"/admin/login", url.Values{"csrf": {m[1]}, "password": {password}})
	if err != nil {
		t.Fatal(err)
	}
	if resp.StatusCode != http.StatusSeeOther || resp.Header.Get("Location") != "/admin" {
		t.Fatalf("admin login: status %d, location %q", resp.StatusCode, resp.Header.Get("Location"))
	}
	var cookie *http.Cookie
	for _, c := range resp.Cookies() {
		if c.Name == adminCookie {
			cookie = c
		}
	}
	body(t, resp)
	return cookie
}

func TestAdminDisabledWithoutPassword(t *testing.T) {
	ts, _, _ := newTestServer(t)
	for _, path := range []string{"/admin", "/admin/login"} {
		resp := get(t, newWebClient(t), ts.URL+path)
		body(t, resp)
		if resp.StatusCode != http.StatusNotFound {
			t.Errorf("GET %s without an admin password: %d, want 404", path, resp.StatusCode)
		}
	}
}

func TestAdminLoginCSRFSessionAndLogout(t *testing.T) {
	ts, srv, _, password := newAdminTestServer(t)
	client := newWebClient(t)

	// No admin session: the dashboard redirects to the login form.
	resp := get(t, client, ts.URL+"/admin")
	body(t, resp)
	if resp.StatusCode != http.StatusSeeOther || resp.Header.Get("Location") != "/admin/login" {
		t.Fatalf("GET /admin signed out: %d %q", resp.StatusCode, resp.Header.Get("Location"))
	}

	// The login form requires CSRF.
	loginResp := get(t, client, ts.URL+"/admin/login")
	loginPage := body(t, loginResp)
	token := csrfField.FindStringSubmatch(loginPage)[1]
	badCSRF, err := client.PostForm(ts.URL+"/admin/login", url.Values{"csrf": {"wrong"}, "password": {password}})
	if err != nil {
		t.Fatal(err)
	}
	body(t, badCSRF)
	if badCSRF.StatusCode != http.StatusBadRequest {
		t.Errorf("admin login without CSRF: %d, want 400", badCSRF.StatusCode)
	}

	// Wrong password does not create an admin session.
	wrong, err := client.PostForm(ts.URL+"/admin/login", url.Values{"csrf": {token}, "password": {"wrong password"}})
	if err != nil {
		t.Fatal(err)
	}
	wrongPage := body(t, wrong)
	if wrong.StatusCode != http.StatusUnauthorized || !strings.Contains(wrongPage, "Wrong password.") {
		t.Errorf("wrong admin password: %d %s", wrong.StatusCode, wrongPage)
	}
	if resp := get(t, client, ts.URL+"/admin"); resp.StatusCode != http.StatusSeeOther {
		t.Errorf("wrong password still reached the admin page: %d", resp.StatusCode)
	}

	// Correct password opens the dashboard under a separate, noindex, strict cookie.
	adminCookieSet := adminLogin(t, ts, client, password)
	resp = get(t, client, ts.URL+"/admin")
	page := body(t, resp)
	if resp.StatusCode != http.StatusOK || !strings.Contains(page, "Admin panel") ||
		!strings.Contains(page, "Gathers") || !strings.Contains(page, "Accounts") {
		t.Fatalf("admin dashboard: %d %s", resp.StatusCode, page)
	}
	if got := resp.Header.Get("X-Robots-Tag"); !strings.Contains(got, "noindex") {
		t.Errorf("admin X-Robots-Tag = %q, want noindex", got)
	}
	if adminCookieSet == nil || !adminCookieSet.HttpOnly || adminCookieSet.SameSite != http.SameSiteStrictMode ||
		adminCookieSet.Path != "/admin" {
		t.Errorf("admin cookie flags: %+v", adminCookieSet)
	}

	// A session is bound to the configured password hash: rotating it locks out the
	// session even before expiry, and restoring the hash restores that session.
	oldHash := srv.cfg.AdminPasswordHash
	rotated, err := auth.HashPassword("a different rotated admin password")
	if err != nil {
		t.Fatal(err)
	}
	srv.cfg.AdminPasswordHash = rotated
	resp = get(t, client, ts.URL+"/admin")
	body(t, resp)
	if resp.StatusCode != http.StatusSeeOther || resp.Header.Get("Location") != "/admin/login" {
		t.Errorf("old admin session after password rotation: %d %q", resp.StatusCode, resp.Header.Get("Location"))
	}
	srv.cfg.AdminPasswordHash = oldHash
	resp = get(t, client, ts.URL+"/admin")
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Errorf("admin session after restoring the hash: %d, want 200", resp.StatusCode)
	}

	// CSRF is checked on logout.
	resp, err = client.PostForm(ts.URL+"/admin/logout", url.Values{"csrf": {"wrong"}})
	if err != nil {
		t.Fatal(err)
	}
	body(t, resp)
	if resp.StatusCode != http.StatusBadRequest {
		t.Errorf("admin logout without CSRF: %d, want 400", resp.StatusCode)
	}
	csrf := csrfFor(t, client, ts.URL)
	resp, err = client.PostForm(ts.URL+"/admin/logout", url.Values{"csrf": {csrf}})
	if err != nil {
		t.Fatal(err)
	}
	body(t, resp)
	if resp.StatusCode != http.StatusSeeOther || resp.Header.Get("Location") != "/admin/login" {
		t.Errorf("admin logout: %d %q", resp.StatusCode, resp.Header.Get("Location"))
	}
	resp = get(t, client, ts.URL+"/admin")
	body(t, resp)
	if resp.StatusCode != http.StatusSeeOther || resp.Header.Get("Location") != "/admin/login" {
		t.Errorf("admin still signed in after logout: %d %q", resp.StatusCode, resp.Header.Get("Location"))
	}
}

func TestAdminBanAndUnbanAccount(t *testing.T) {
	ts, _, st, password := newAdminTestServer(t)
	aliceClient, aliceAuth := webRegister(t, ts, "Alice")
	aliceID := aliceAuth.Account.ID
	bob := registerAccount(t, ts, "Bob", "correct horse battery")
	bobID := bob.Account.ID

	// A regular signed-in player cannot call an admin action, even with their own CSRF
	// token and cookie jar.
	nonAdmin, err := aliceClient.PostForm(ts.URL+"/admin/accounts/"+strconv.FormatInt(bobID, 10)+"/ban",
		url.Values{"csrf": {csrfFor(t, aliceClient, ts.URL)}, "reason": {"not an admin"}})
	if err != nil {
		t.Fatal(err)
	}
	body(t, nonAdmin)
	if nonAdmin.StatusCode != http.StatusSeeOther || nonAdmin.Header.Get("Location") != "/admin/login" {
		t.Errorf("non-admin admin POST: %d %q", nonAdmin.StatusCode, nonAdmin.Header.Get("Location"))
	}
	if account, err := st.AccountByID(context.Background(), bobID); err != nil || account.BannedAt != 0 {
		t.Errorf("non-admin POST changed Bob: %+v %v", account, err)
	}

	admin := newWebClient(t)
	adminLogin(t, ts, admin, password)
	csrf := csrfFor(t, admin, ts.URL)

	// A bad CSRF token changes nothing.
	bad, err := admin.PostForm(ts.URL+"/admin/accounts/"+strconv.FormatInt(aliceID, 10)+"/ban",
		url.Values{"csrf": {"wrong"}, "reason": {"should not stick"}})
	if err != nil {
		t.Fatal(err)
	}
	body(t, bad)
	account, err := st.AccountByID(context.Background(), aliceID)
	if err != nil {
		t.Fatal(err)
	}
	if account.BannedAt != 0 {
		t.Fatalf("ban without CSRF changed the account: %+v", account)
	}

	// Ban from playing.
	banResp, err := admin.PostForm(ts.URL+"/admin/accounts/"+strconv.FormatInt(aliceID, 10)+"/ban",
		url.Values{"csrf": {csrf}, "reason": {"Cheating in a gather"}, "q": {"ali"}})
	if err != nil {
		t.Fatal(err)
	}
	body(t, banResp)
	if banResp.StatusCode != http.StatusSeeOther {
		t.Fatalf("ban: status %d", banResp.StatusCode)
	}
	adminPage := followGet(t, admin, ts.URL, banResp)
	for _, want := range []string{"Account banned from playing", "Banned", "Cheating in a gather", "Alice"} {
		if !strings.Contains(adminPage, want) {
			t.Errorf("admin page after ban missing %q", want)
		}
	}
	account, err = st.AccountByID(context.Background(), aliceID)
	if err != nil {
		t.Fatal(err)
	}
	if account.BannedAt == 0 || account.BanReason != "Cheating in a gather" {
		t.Errorf("account after ban = bannedAt %d reason %q", account.BannedAt, account.BanReason)
	}

	// The ban is from playing, not from the website. The existing website session keeps
	// working and its header tells the account why it cannot play.
	profileResp := get(t, aliceClient, ts.URL+"/player/Alice")
	profilePage := body(t, profileResp)
	if profileResp.StatusCode != http.StatusOK || !strings.Contains(profilePage, "Banned from playing.") ||
		!strings.Contains(profilePage, "Cheating in a gather") {
		t.Errorf("banned account website page: %d %s", profileResp.StatusCode, profilePage)
	}
	meReq, _ := http.NewRequest("GET", ts.URL+"/api/me", nil)
	meReq.Header.Set("Authorization", "Bearer "+aliceAuth.Token)
	meResp, err := ts.Client().Do(meReq)
	if err != nil {
		t.Fatal(err)
	}
	body(t, meResp)
	if meResp.StatusCode != http.StatusOK {
		t.Errorf("banned account API session: %d, want 200 (play ban only)", meResp.StatusCode)
	}

	// The public profile API must not expose the moderation fields.
	publicResp := get(t, ts.Client(), ts.URL+"/api/players/Alice")
	public := body(t, publicResp)
	if publicResp.StatusCode != http.StatusOK {
		t.Fatalf("public profile: %d %s", publicResp.StatusCode, public)
	}
	if strings.Contains(public, `"ban_reason"`) || strings.Contains(public, `"banned_at"`) {
		t.Errorf("public profile leaked ban fields: %s", public)
	}

	// Unban restores the account.
	unbanResp, err := admin.PostForm(ts.URL+"/admin/accounts/"+strconv.FormatInt(aliceID, 10)+"/unban",
		url.Values{"csrf": {csrf}, "q": {"ali"}})
	if err != nil {
		t.Fatal(err)
	}
	body(t, unbanResp)
	unbanPage := followGet(t, admin, ts.URL, unbanResp)
	if !strings.Contains(unbanPage, "Account unbanned") {
		t.Errorf("admin page after unban missing notice")
	}
	account, err = st.AccountByID(context.Background(), aliceID)
	if err != nil {
		t.Fatal(err)
	}
	if account.BannedAt != 0 || account.BanReason != "" {
		t.Errorf("account after unban = bannedAt %d reason %q", account.BannedAt, account.BanReason)
	}
	// The website banner is gone as well.
	profilePage = body(t, get(t, aliceClient, ts.URL+"/player/Alice"))
	if strings.Contains(profilePage, "Banned from playing.") {
		t.Error("ban banner survived the unban")
	}
}

// seedAdminGathers seeds one completed 3v3 gather with linked tables and one live
// gather. The completed gather is a valid TrueSkill match (equal 1000 teams, Alpha wins),
// so its deletion exercises the rating rebuild.
func seedAdminGathers(t *testing.T, ts *httptest.Server, st *store.Store) []int64 {
	t.Helper()
	names := []string{"Alice", "Bob", "Carol", "Dave", "Eve", "Frank"}
	ids := make([]int64, 0, len(names))
	for _, name := range names {
		ids = append(ids, registerAccount(t, ts, name, "correct horse battery").Account.ID)
	}
	aliceID, bobID, carolID, daveID, eveID, frankID := ids[0], ids[1], ids[2], ids[3], ids[4], ids[5]
	exec := func(query string, args ...any) {
		t.Helper()
		if _, err := st.DB().ExecContext(context.Background(), query, args...); err != nil {
			t.Fatalf("seed admin gather: %v", err)
		}
	}
	now := int64(1_800_000_000)
	exec(`INSERT INTO matches (id, started_at, ended_at, status, alpha_wins, bravo_wins, drawn_maps, maps_played, winner_team, map1, pick1_team)
		VALUES (1, ?, ?, 'completed', 1, 0, 0, 1, 'alpha', 'ctf_Guardian', 'alpha')`, now, now+600)
	exec(`INSERT INTO match_players (match_id, account_id, username, team, captain, mmr_before, mmr_after) VALUES
		(1, ?, 'Alice', 'alpha', 1, 1000, 1021),
		(1, ?, 'Carol', 'alpha', 0, 1000, 1021),
		(1, ?, 'Eve', 'alpha', 0, 1000, 1021),
		(1, ?, 'Bob', 'bravo', 1, 1000, 979),
		(1, ?, 'Dave', 'bravo', 0, 1000, 979),
		(1, ?, 'Frank', 'bravo', 0, 1000, 979)`,
		aliceID, carolID, eveID, bobID, daveID, frankID)
	// The TrueSkill values of the equal-team 3v3 above (Alpha wins).
	const (
		alphaMu = 27.676595194489245
		bravoMu = 22.323404805510755
		sigma   = 7.956805233846696
	)
	exec(`UPDATE accounts SET mmr = 1021, mmr_mu = ?, mmr_sigma = ?, mmr_games = 1 WHERE id IN (?, ?, ?)`,
		alphaMu, sigma, aliceID, carolID, eveID)
	exec(`UPDATE accounts SET mmr = 979, mmr_mu = ?, mmr_sigma = ?, mmr_games = 1 WHERE id IN (?, ?, ?)`,
		bravoMu, sigma, bobID, daveID, frankID)
	exec(`INSERT INTO match_maps (match_id, map_number, map_name, pick_team, pick_kind, winner_team, alpha_caps, bravo_caps, duration_seconds, ended_at)
		VALUES (1, 1, 'ctf_Guardian', 'alpha', 'pick', 'alpha', 3, 1, 600, ?)`, now+600)
	exec(`INSERT INTO player_map_stats (match_id, map_number, account_id, team, kills, deaths, captures, shots_fired, shots_hit)
		VALUES (1, 1, ?, 'alpha', 10, 3, 1, 20, 10), (1, 1, ?, 'bravo', 4, 9, 0, 15, 5)`, aliceID, bobID)
	exec(`INSERT INTO gather_weapon_stats (match_id, map_number, account_id, weapon, shots_fired, shots_hit, kills)
		VALUES (1, 1, ?, 'AK-74', 10, 5, 2)`, aliceID)
	exec(`INSERT INTO match_map_events (match_id, map_number, account_id, kind, x, y)
		VALUES (1, 1, ?, 'kill', 10, 20)`, aliceID)
	exec(`INSERT INTO gather_honours (match_id, voter_account_id, target_account_id, kind, created_at)
		VALUES (1, ?, ?, 'honour', ?)`, bobID, aliceID, now+610)
	// A second, live row: the admin panel must refuse to delete it.
	exec(`INSERT INTO matches (id, started_at, status) VALUES (2, ?, 'live')`, now+700)
	return ids
}

func TestAdminDeleteGatherCascadesAndRefusesLive(t *testing.T) {
	ts, _, st, password := newAdminTestServer(t)
	ids := seedAdminGathers(t, ts, st)

	admin := newWebClient(t)
	adminLogin(t, ts, admin, password)
	csrf := csrfFor(t, admin, ts.URL)

	// A live gather is refused.
	live, err := admin.PostForm(ts.URL+"/admin/gathers/2/delete", url.Values{"csrf": {csrf}})
	if err != nil {
		t.Fatal(err)
	}
	body(t, live)
	if live.StatusCode != http.StatusSeeOther || !strings.Contains(live.Header.Get("Location"), "error=gather_live") {
		t.Fatalf("delete live gather: %d %q", live.StatusCode, live.Header.Get("Location"))
	}
	if got := scalarInt(t, st, `SELECT COUNT(*) FROM matches WHERE id = 2`); got != 1 {
		t.Fatalf("live gather was deleted: %d", got)
	}

	// While that live gather exists, a completed gather cannot be deleted: the running
	// server's in-memory ratings could otherwise overwrite the rebuild.
	active, err := admin.PostForm(ts.URL+"/admin/gathers/1/delete", url.Values{"csrf": {csrf}})
	if err != nil {
		t.Fatal(err)
	}
	body(t, active)
	if active.StatusCode != http.StatusSeeOther || !strings.Contains(active.Header.Get("Location"), "error=gather_active") {
		t.Fatalf("delete completed gather during live gather: %d %q", active.StatusCode, active.Header.Get("Location"))
	}
	if got := scalarInt(t, st, `SELECT COUNT(*) FROM matches WHERE id = 1`); got != 1 {
		t.Fatalf("completed gather was deleted while a live gather existed: %d", got)
	}
	// Simulate the live gather finishing (it has no rating rows).
	exec := func(query string) {
		t.Helper()
		if _, err := st.DB().ExecContext(context.Background(), query); err != nil {
			t.Fatalf("seed cleanup: %v", err)
		}
	}
	exec(`DELETE FROM matches WHERE id = 2`)

	// A completed gather is removed together with every linked row.
	del, err := admin.PostForm(ts.URL+"/admin/gathers/1/delete", url.Values{"csrf": {csrf}})
	if err != nil {
		t.Fatal(err)
	}
	body(t, del)
	if del.StatusCode != http.StatusSeeOther || !strings.Contains(del.Header.Get("Location"), "notice=gather_deleted") {
		t.Fatalf("delete gather: %d %q", del.StatusCode, del.Header.Get("Location"))
	}
	followGet(t, admin, ts.URL, del)
	for _, table := range []string{"match_players", "match_maps", "player_map_stats", "gather_weapon_stats", "match_map_events", "gather_honours"} {
		if got := scalarInt(t, st, `SELECT COUNT(*) FROM `+table+` WHERE match_id = 1`); got != 0 {
			t.Errorf("%s rows after delete: %d", table, got)
		}
	}
	if got := scalarInt(t, st, `SELECT COUNT(*) FROM matches WHERE id = 1`); got != 0 {
		t.Errorf("match row after delete: %d", got)
	}
	// The six accounts roll back to their pre-TrueSkill baseline, and the honour that
	// depended on the gather is gone.
	for _, id := range ids {
		a, err := st.AccountByID(context.Background(), id)
		if err != nil {
			t.Fatal(err)
		}
		if a.MMR != 1000 || a.MMRGames != 0 || a.Honour != 0 {
			t.Errorf("account %d after deletion = MMR %d games %d honour %d, want 1000/0/0", id, a.MMR, a.MMRGames, a.Honour)
		}
	}

	// The public gather list and page no longer show it.
	gathersPage := body(t, get(t, newWebClient(t), ts.URL+"/gathers"))
	if strings.Contains(gathersPage, "Gather #1") {
		t.Error("deleted gather still appears in the public gather list")
	}
	gatherPage := get(t, newWebClient(t), ts.URL+"/gather/1")
	body(t, gatherPage)
	if gatherPage.StatusCode != http.StatusNotFound {
		t.Errorf("deleted gather page: %d, want 404", gatherPage.StatusCode)
	}

	// A missing gather is reported without a server error.
	missing, err := admin.PostForm(ts.URL+"/admin/gathers/99/delete", url.Values{"csrf": {csrf}})
	if err != nil {
		t.Fatal(err)
	}
	body(t, missing)
	if missing.StatusCode != http.StatusSeeOther || !strings.Contains(missing.Header.Get("Location"), "error=gather_missing") {
		t.Errorf("delete missing gather: %d %q", missing.StatusCode, missing.Header.Get("Location"))
	}
}

// scalarInt runs a single-value count query for the admin tests.
func scalarInt(t *testing.T, st *store.Store, query string, args ...any) int64 {
	t.Helper()
	var n int64
	if err := st.DB().QueryRowContext(context.Background(), query, args...).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}
