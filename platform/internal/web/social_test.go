package web

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"mime/multipart"
	"net/http"
	"net/http/cookiejar"
	"net/http/httptest"
	"net/url"
	"regexp"
	"strings"
	"testing"
	"time"

	"soldatreloaded/platform/internal/store"
)

// newWebClient is a browser-like client with a cookie jar that does not follow redirects,
// so tests can inspect the post/redirect/get response and its message.
func newWebClient(t *testing.T) *http.Client {
	t.Helper()
	jar, err := cookiejar.New(nil)
	if err != nil {
		t.Fatal(err)
	}
	return &http.Client{Jar: jar, CheckRedirect: func(req *http.Request, via []*http.Request) error {
		return http.ErrUseLastResponse
	}}
}

var csrfField = regexp.MustCompile(`name="csrf" value="([^"]+)"`)

// webRegister creates an account through the website form, leaving the client with the
// session and CSRF cookies a browser would hold, and returns the bearer token too.
func webRegister(t *testing.T, ts *httptest.Server, username string) (*http.Client, authResponse) {
	t.Helper()
	const password = "correct horse battery"
	client := newWebClient(t)
	resp := get(t, client, ts.URL+"/register")
	html := body(t, resp)
	m := csrfField.FindStringSubmatch(html)
	if len(m) != 2 {
		t.Fatalf("register page has no csrf field")
	}
	form := url.Values{"csrf": {m[1]}, "username": {username}, "password": {password}, "confirm": {password}}
	resp, err := client.PostForm(ts.URL+"/register", form)
	if err != nil {
		t.Fatal(err)
	}
	body(t, resp)
	if resp.StatusCode != http.StatusSeeOther {
		t.Fatalf("web register %s: status %d", username, resp.StatusCode)
	}
	payload, _ := json.Marshal(credentials{Username: username, Password: password})
	apiResp, err := ts.Client().Post(ts.URL+"/api/auth/login", "application/json", bytes.NewReader(payload))
	if err != nil {
		t.Fatal(err)
	}
	var auth authResponse
	if text := body(t, apiResp); json.Unmarshal([]byte(text), &auth) != nil || auth.Token == "" {
		t.Fatalf("api login %s: %s", username, text)
	}
	return client, auth
}

// csrfFor reads the CSRF cookie the website set for the signed-in client.
func csrfFor(t *testing.T, client *http.Client, base string) string {
	t.Helper()
	u, err := url.Parse(base + "/")
	if err != nil {
		t.Fatal(err)
	}
	for _, c := range client.Jar.Cookies(u) {
		if c.Name == csrfCookie {
			return c.Value
		}
	}
	t.Fatal("client has no CSRF cookie")
	return ""
}

func postForm(t *testing.T, client *http.Client, target string, form url.Values) (*http.Response, string) {
	t.Helper()
	resp, err := client.PostForm(target, form)
	if err != nil {
		t.Fatal(err)
	}
	return resp, body(t, resp)
}

// followGet follows a post/redirect/get redirect with a GET and returns the final page.
func followGet(t *testing.T, client *http.Client, base string, resp *http.Response) string {
	t.Helper()
	loc := resp.Header.Get("Location")
	if resp.StatusCode != http.StatusSeeOther || loc == "" {
		t.Fatalf("expected 303 with a Location, got %d %q", resp.StatusCode, loc)
	}
	target := loc
	if strings.HasPrefix(loc, "/") {
		target = base + loc
	}
	return body(t, get(t, client, target))
}

// multipartProfile posts the profile settings form the way a browser does, with an
// optional avatar file and the remove-avatar checkbox.
func multipartProfile(t *testing.T, client *http.Client, base, csrf, faction, gender, hobbies, filename string, avatar []byte, remove bool) (*http.Response, string) {
	t.Helper()
	var buf bytes.Buffer
	mw := multipart.NewWriter(&buf)
	fields := [][2]string{
		{"csrf", csrf}, {"faction", faction}, {"gender", gender}, {"hobbies", hobbies},
	}
	for _, f := range fields {
		if err := mw.WriteField(f[0], f[1]); err != nil {
			t.Fatal(err)
		}
	}
	if remove {
		if err := mw.WriteField("remove_avatar", "1"); err != nil {
			t.Fatal(err)
		}
	}
	if filename != "" {
		fw, err := mw.CreateFormFile("avatar", filename)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := fw.Write(avatar); err != nil {
			t.Fatal(err)
		}
	}
	if err := mw.Close(); err != nil {
		t.Fatal(err)
	}
	req, err := http.NewRequest("POST", base+"/settings/profile", &buf)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Content-Type", mw.FormDataContentType())
	resp, err := client.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	return resp, body(t, resp)
}

func webTestPNG(t *testing.T) []byte {
	t.Helper()
	data, err := base64.StdEncoding.DecodeString("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")
	if err != nil {
		t.Fatal(err)
	}
	return data
}

func webTestJPEG() []byte {
	return append([]byte{0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 'J', 'F', 'I', 'F', 0x00}, []byte("fake jpeg body")...)
}

func webTestWebP() []byte {
	return append([]byte("RIFF\x24\x00\x00\x00WEBPVP8 "), []byte("fake webp body")...)
}

func TestSocialNavAndProtectedPages(t *testing.T) {
	ts, _, _ := newTestServer(t)
	guest := newWebClient(t)
	base := ts.URL

	// Social is linked from the header navigation and the footer of public pages.
	resp := get(t, guest, base+"/")
	home := body(t, resp)
	if got := strings.Count(home, `href="/social"`); got != 2 {
		t.Errorf("home page has %d Social links, want nav and footer", got)
	}
	if strings.Contains(home, `href="/settings/profile"`) {
		t.Error("guest page shows a Settings link")
	}

	// Settings and Social are authenticated-only; guests are sent to the login page with
	// a next path back to the page they wanted.
	for _, path := range []string{"/social", "/settings/profile"} {
		resp := get(t, guest, base+path)
		body(t, resp)
		want := "/login?next=" + url.QueryEscape(path)
		if resp.StatusCode != http.StatusSeeOther || resp.Header.Get("Location") != want {
			t.Errorf("%s as guest: %d %q, want 303 %q", path, resp.StatusCode, resp.Header.Get("Location"), want)
		}
	}
	// A guest POST is bounced to the login page before CSRF or any change.
	resp, _ = postForm(t, guest, base+"/social/clan/create", url.Values{"name": {"Red Star"}, "tag": {"RS"}})
	if resp.StatusCode != http.StatusSeeOther || resp.Header.Get("Location") != "/login?next=%2Fsocial" {
		t.Errorf("guest clan create: %d %q", resp.StatusCode, resp.Header.Get("Location"))
	}

	alice, _ := webRegister(t, ts, "Alice")

	// Signing in from the redirect returns to the page the guest originally wanted.
	guestJar := newWebClient(t)
	resp = get(t, guestJar, base+"/social")
	body(t, resp)
	loginPage := get(t, guestJar, base+resp.Header.Get("Location"))
	loginHTML := body(t, loginPage)
	lm := csrfField.FindStringSubmatch(loginHTML)
	if len(lm) != 2 {
		t.Fatal("login page has no csrf field after the redirect")
	}
	resp, _ = postForm(t, guestJar, base+"/login", url.Values{
		"csrf": {lm[1]}, "username": {"Alice"}, "password": {"correct horse battery"}, "next": {"/social"},
	})
	if resp.StatusCode != http.StatusSeeOther || resp.Header.Get("Location") != "/social" {
		t.Errorf("login with next: %d %q, want 303 /social", resp.StatusCode, resp.Header.Get("Location"))
	}

	// Settings: form, CSRF, faction select, avatar upload, queer-friendly note.
	resp = get(t, alice, base+"/settings/profile")
	settings := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("settings page: %d", resp.StatusCode)
	}
	if strings.Contains(settings, "{{") || strings.Contains(settings, "%!") {
		t.Error("settings template output looks unfinished")
	}
	for _, want := range []string{
		"<title>Profile settings — Soldat Reloaded</title>",
		`<a href="/settings/profile" aria-current="page">Settings</a>`,
		`name="faction"`, `value="communists"`, `value="fascists"`,
		`name="gender"`, `name="hobbies"`, `name="avatar"`, `type="file"`,
		`name="remove_avatar"`, `name="csrf"`, "Soldat Reloaded is LGBTQIA+ friendly.",
	} {
		if !strings.Contains(settings, want) {
			t.Errorf("settings page missing %q", want)
		}
	}

	// Social: every required section and form, with the nav entry marked current.
	resp = get(t, alice, base+"/social")
	social := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("social page: %d", resp.StatusCode)
	}
	if strings.Contains(social, "{{") || strings.Contains(social, "%!") {
		t.Error("social template output looks unfinished")
	}
	for _, want := range []string{
		"<title>Social — Soldat Reloaded</title>",
		`<a href="/social" aria-current="page">Social</a>`,
		"Your faction", "Your clan", "Clans", "Create a clan", "Friends", "Friend requests",
		`href="/settings/profile"`,
		`action="/social/clan/create"`, `action="/social/clan/join"`,
		`action="/social/friends/add"`,
		`name="csrf"`,
	} {
		if !strings.Contains(social, want) {
			t.Errorf("social page missing %q", want)
		}
	}

	// The account nav reaches settings, the own profile reaches settings, and another
	// player's profile does not show the edit link.
	if !strings.Contains(social, `href="/settings/profile"`) || !strings.Contains(social, `href="/player/Alice"`) {
		t.Error("account nav is missing the profile/settings links")
	}
	resp = get(t, alice, base+"/player/Alice")
	own := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("own profile: %d", resp.StatusCode)
	}
	if !strings.Contains(own, `href="/settings/profile"`) || !strings.Contains(own, "Edit profile settings") {
		t.Error("own profile page has no link to profile settings")
	}
	webRegister(t, ts, "Bob")
	resp = get(t, alice, base+"/player/Bob")
	other := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("other profile: %d", resp.StatusCode)
	}
	if strings.Contains(other, "Edit profile settings") {
		t.Error("another player's profile shows the edit link")
	}

	// /api/social requires a session or bearer token.
	resp = get(t, guest, base+"/api/social")
	text := body(t, resp)
	if resp.StatusCode != http.StatusUnauthorized || !strings.Contains(text, `"error":"sign in first"`) {
		t.Errorf("guest /api/social: %d %s", resp.StatusCode, text)
	}
}

func TestSettingsProfileSaveValidationAndAvatar(t *testing.T) {
	ts, _, st := newTestServer(t)
	base := ts.URL
	ctx := context.Background()
	alice, auth := webRegister(t, ts, "Alice")
	aliceID := auth.Account.ID

	// --- Text fields save and redirect with a notice ---
	csrf := csrfFor(t, alice, base)
	resp, _ := postForm(t, alice, base+"/settings/profile", url.Values{
		"csrf": {csrf}, "faction": {"communists"}, "gender": {"she/her"}, "hobbies": {"gathers and music"},
	})
	page := followGet(t, alice, base, resp)
	for _, want := range []string{"Profile saved.", `value="she/her"`, "gathers and music", "selected>Communists"} {
		if !strings.Contains(page, want) {
			t.Errorf("settings page after save missing %q", want)
		}
	}

	// Public profile page and APIs carry the fields alongside the old ones.
	resp = get(t, alice, base+"/player/Alice")
	profilePage := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("profile page: %d", resp.StatusCode)
	}
	for _, want := range []string{"Communists", "she/her", "gathers and music", "Edit profile settings", "<dt>Faction</dt><dd>Communists</dd>", "<dt>Clan</dt><dd>No clan</dd>"} {
		if !strings.Contains(profilePage, want) {
			t.Errorf("profile page missing %q", want)
		}
	}
	// Without an avatar the initial fallback is shown.
	if !strings.Contains(profilePage, `<span class="avatar avatar-big">A</span>`) {
		t.Error("profile page has no initial fallback for a player without an avatar")
	}

	type profileJSON struct {
		Account    store.Account         `json:"account"`
		Stats      store.Stats           `json:"stats"`
		Deathmatch store.DeathmatchStats `json:"deathmatch"`
		Faction    string                `json:"faction"`
		Gender     string                `json:"gender"`
		Hobbies    string                `json:"hobbies"`
		AvatarURL  string                `json:"avatar_url"`
		Clan       *store.Clan           `json:"clan"`
		Recent     []store.RecentMatch   `json:"recent"`
	}
	decodeProfile := func(path, bearer string) (profileJSON, string) {
		t.Helper()
		req, err := http.NewRequest("GET", base+path, nil)
		if err != nil {
			t.Fatal(err)
		}
		if bearer != "" {
			req.Header.Set("Authorization", "Bearer "+bearer)
		}
		r, err := ts.Client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		text := body(t, r)
		if r.StatusCode != http.StatusOK {
			t.Fatalf("%s: %d %s", path, r.StatusCode, text)
		}
		var out profileJSON
		if err := json.Unmarshal([]byte(text), &out); err != nil {
			t.Fatalf("%s JSON: %v: %s", path, err, text)
		}
		return out, text
	}
	public, publicRaw := decodeProfile("/api/players/Alice", "")
	if public.Account.Username != "Alice" || public.Faction != "communists" || public.Gender != "she/her" ||
		public.Hobbies != "gathers and music" || public.AvatarURL != "" || public.Clan != nil {
		t.Fatalf("public profile JSON: %+v", public)
	}
	for _, want := range []string{`"stats":{`, `"deathmatch":{`, `"recent":`, `"honour_score":`} {
		if !strings.Contains(publicRaw, want) {
			t.Errorf("public profile JSON lost %q", want)
		}
	}
	me, meRaw := decodeProfile("/api/me", auth.Token)
	if me.Faction != "communists" || me.Gender != "she/her" || me.Hobbies != "gathers and music" || me.Clan != nil {
		t.Fatalf("/api/me social fields: %+v", me)
	}
	if !strings.Contains(meRaw, `"faction":"communists","gender":"she/her","hobbies":"gathers and music","avatar_url":"","updated_at":`) {
		t.Fatalf("/api/me JSON shape: %s", meRaw)
	}

	// --- Validation: bad values are refused with a clear message and change nothing ---
	reject := func(label string, form url.Values, wantMsg string) {
		t.Helper()
		form.Set("csrf", csrf)
		resp, _ := postForm(t, alice, base+"/settings/profile", form)
		page := followGet(t, alice, base, resp)
		if !strings.Contains(page, wantMsg) {
			t.Errorf("%s: %q not shown", label, wantMsg)
		}
	}
	reject("invalid faction", url.Values{"faction": {"monarchists"}, "gender": {"x"}, "hobbies": {"y"}}, "Choose Communists, Fascists or no faction.")
	reject("long gender", url.Values{"faction": {"communists"}, "gender": {strings.Repeat("g", 41)}, "hobbies": {"y"}}, "Gender can be at most 40 characters.")
	reject("long hobbies", url.Values{"faction": {"communists"}, "gender": {"x"}, "hobbies": {strings.Repeat("h", 201)}}, "Hobbies can be at most 200 characters.")
	details, err := st.ProfileDetailsFor(ctx, aliceID)
	if err != nil {
		t.Fatal(err)
	}
	if details.Faction != "communists" || details.Gender != "she/her" || details.Hobbies != "gathers and music" {
		t.Fatalf("rejected saves changed the profile: %+v", details)
	}

	// Missing CSRF is a 400 and changes nothing.
	resp, _ = postForm(t, alice, base+"/settings/profile", url.Values{
		"faction": {"fascists"}, "gender": {"x"}, "hobbies": {"y"},
	})
	if resp.StatusCode != http.StatusBadRequest {
		t.Errorf("POST without csrf: %d, want 400", resp.StatusCode)
	}
	if details, _ = st.ProfileDetailsFor(ctx, aliceID); details.Faction != "communists" {
		t.Error("CSRF failure changed the profile")
	}

	// A guest POST is redirected to login and changes nothing.
	guest := newWebClient(t)
	resp, _ = postForm(t, guest, base+"/settings/profile", url.Values{
		"csrf": {"whatever"}, "faction": {"fascists"}, "gender": {"x"}, "hobbies": {"y"},
	})
	if resp.StatusCode != http.StatusSeeOther || resp.Header.Get("Location") != "/login?next=%2Fsettings%2Fprofile" {
		t.Errorf("guest profile POST: %d %q", resp.StatusCode, resp.Header.Get("Location"))
	}
	if details, _ = st.ProfileDetailsFor(ctx, aliceID); details.Faction != "communists" {
		t.Error("guest POST changed the profile")
	}

	// --- Avatar upload: PNG stored, served with detected type and cache headers ---
	png := webTestPNG(t)
	csrf = csrfFor(t, alice, base)
	resp, _ = multipartProfile(t, alice, base, csrf, "communists", "she/her", "gathers and music", "pixel.png", png, false)
	page = followGet(t, alice, base, resp)
	if !strings.Contains(page, "Profile saved, avatar updated.") {
		t.Error("avatar upload notice missing")
	}
	imgResp := get(t, ts.Client(), base+"/avatars/Alice")
	img := body(t, imgResp)
	if imgResp.StatusCode != http.StatusOK || imgResp.Header.Get("Content-Type") != "image/png" || img != string(png) {
		t.Fatalf("avatar response: status=%d type=%q bytes=%d", imgResp.StatusCode, imgResp.Header.Get("Content-Type"), len(img))
	}
	cc := imgResp.Header.Get("Cache-Control")
	if !strings.Contains(cc, "public") || !strings.Contains(cc, "max-age=") {
		t.Errorf("avatar Cache-Control: %q", cc)
	}
	etag := imgResp.Header.Get("ETag")
	if etag == "" {
		t.Error("avatar response has no ETag")
	} else {
		req, _ := http.NewRequest("GET", base+"/avatars/Alice", nil)
		req.Header.Set("If-None-Match", etag)
		cached, err := ts.Client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		body(t, cached)
		if cached.StatusCode != http.StatusNotModified {
			t.Errorf("conditional avatar request: %d, want 304", cached.StatusCode)
		}
	}

	// The profile page and API show the versioned avatar URL.
	resp = get(t, alice, base+"/player/Alice")
	profilePage = body(t, resp)
	if !strings.Contains(profilePage, `<img class="avatar avatar-big avatar-img" src="/avatars/Alice?v=`) {
		t.Error("profile page has no avatar image")
	}
	withAvatar, _ := decodeProfile("/api/players/Alice", "")
	v1 := withAvatar.AvatarURL
	if !regexp.MustCompile(`^/avatars/Alice\?v=\d+$`).MatchString(v1) {
		t.Fatalf("avatar_url: %q", v1)
	}

	// --- JPEG replaces PNG; the URL version bumps even within the same second ---
	jpeg := webTestJPEG()
	csrf = csrfFor(t, alice, base)
	resp, _ = multipartProfile(t, alice, base, csrf, "communists", "she/her", "gathers and music", "pixel.jpg", jpeg, false)
	page = followGet(t, alice, base, resp)
	if !strings.Contains(page, "Profile saved, avatar updated.") {
		t.Error("jpeg upload notice missing")
	}
	imgResp = get(t, ts.Client(), base+"/avatars/Alice")
	if imgResp.Header.Get("Content-Type") != "image/jpeg" || body(t, imgResp) != string(jpeg) {
		t.Error("avatar was not replaced by the JPEG")
	}
	withAvatar, _ = decodeProfile("/api/players/Alice", "")
	v2 := withAvatar.AvatarURL
	if v2 == v1 {
		t.Errorf("avatar_url did not change after a new upload: %q", v2)
	}

	// --- WebP works too ---
	webp := webTestWebP()
	csrf = csrfFor(t, alice, base)
	resp, _ = multipartProfile(t, alice, base, csrf, "communists", "she/her", "gathers and music", "pixel.webp", webp, false)
	followGet(t, alice, base, resp)
	imgResp = get(t, ts.Client(), base+"/avatars/Alice")
	if imgResp.Header.Get("Content-Type") != "image/webp" || body(t, imgResp) != string(webp) {
		t.Error("avatar was not replaced by the WebP")
	}

	// --- Bad uploads are refused and leave the previous avatar in place ---
	csrf = csrfFor(t, alice, base)
	resp, _ = multipartProfile(t, alice, base, csrf, "communists", "she/her", "gathers and music", "notes.txt", []byte("not an image"), false)
	page = followGet(t, alice, base, resp)
	if !strings.Contains(page, "Avatar must be a PNG, JPEG or WebP image.") {
		t.Error("bad avatar type message missing")
	}
	big := make([]byte, store.MaxAvatarBytes+1)
	copy(big, png)
	csrf = csrfFor(t, alice, base)
	resp, _ = multipartProfile(t, alice, base, csrf, "communists", "she/her", "gathers and music", "big.png", big, false)
	page = followGet(t, alice, base, resp)
	if !strings.Contains(page, "Avatars can be at most 512 KiB.") {
		t.Error("oversized avatar message missing")
	}
	imgResp = get(t, ts.Client(), base+"/avatars/Alice")
	if imgResp.Header.Get("Content-Type") != "image/webp" || body(t, imgResp) != string(webp) {
		t.Error("a rejected upload changed the stored avatar")
	}

	// --- Remove wins over a file selected in the same submission ---
	csrf = csrfFor(t, alice, base)
	resp, _ = multipartProfile(t, alice, base, csrf, "communists", "she/her", "gathers and music", "pixel.png", png, true)
	page = followGet(t, alice, base, resp)
	if !strings.Contains(page, "Profile saved, avatar removed.") {
		t.Error("avatar removal notice missing")
	}
	resp = get(t, ts.Client(), base+"/avatars/Alice")
	body(t, resp)
	if resp.StatusCode != http.StatusNotFound {
		t.Errorf("avatar after remove: %d, want 404", resp.StatusCode)
	}
	resp = get(t, alice, base+"/player/Alice")
	profilePage = body(t, resp)
	if strings.Contains(profilePage, `/avatars/Alice`) {
		t.Error("profile page still shows the removed avatar")
	}
	if !strings.Contains(profilePage, `<span class="avatar avatar-big">A</span>`) {
		t.Error("profile page lost the initial fallback after removing the avatar")
	}
	withAvatar, _ = decodeProfile("/api/players/Alice", "")
	if withAvatar.AvatarURL != "" {
		t.Errorf("avatar_url after remove: %q", withAvatar.AvatarURL)
	}
	// Missing avatars, unknown players and invalid usernames are 404s.
	for _, path := range []string{"/avatars/Alice", "/avatars/Nobody", "/avatars/bad%20name"} {
		resp = get(t, ts.Client(), base+path)
		body(t, resp)
		if resp.StatusCode != http.StatusNotFound {
			t.Errorf("%s: status %d, want 404", path, resp.StatusCode)
		}
	}
}

func TestSocialClanFlow(t *testing.T) {
	ts, _, st := newTestServer(t)
	base := ts.URL
	ctx := context.Background()
	now := time.Now().Unix()
	alice, aliceAuth := webRegister(t, ts, "Alice")
	bob, bobAuth := webRegister(t, ts, "Bob")
	carol, carolAuth := webRegister(t, ts, "Carol")
	// Faction selection itself is covered by the settings test; set them directly here.
	for _, p := range []struct {
		id      int64
		faction string
	}{
		{aliceAuth.Account.ID, store.FactionCommunists},
		{bobAuth.Account.ID, store.FactionCommunists},
		{carolAuth.Account.ID, store.FactionFascists},
	} {
		if err := st.SaveProfile(ctx, p.id, p.faction, "", "", now); err != nil {
			t.Fatal(err)
		}
	}

	// A missing CSRF token is rejected before anything changes.
	resp, _ := postForm(t, alice, base+"/social/clan/create", url.Values{"name": {"Red Star"}, "tag": {"RS"}})
	if resp.StatusCode != http.StatusBadRequest {
		t.Errorf("clan create without csrf: %d, want 400", resp.StatusCode)
	}
	if c, err := st.ClanForAccount(ctx, aliceAuth.Account.ID); err != nil || c != nil {
		t.Fatalf("CSRF failure created a clan: %+v %v", c, err)
	}

	// A bad tag is explained clearly.
	csrf := csrfFor(t, alice, base)
	resp, _ = postForm(t, alice, base+"/social/clan/create", url.Values{"csrf": {csrf}, "name": {"Red Star"}, "tag": {"X"}})
	page := followGet(t, alice, base, resp)
	if !strings.Contains(page, "Clan tag must be 2 to 6 letters or digits (A-Z, 0-9).") {
		t.Error("bad clan tag message missing")
	}

	// Create: the creator is owner and first member; the page shows the roster and actions.
	csrf = csrfFor(t, alice, base)
	resp, _ = postForm(t, alice, base+"/social/clan/create", url.Values{"csrf": {csrf}, "name": {"Red Star"}, "tag": {"rs"}})
	page = followGet(t, alice, base, resp)
	for _, want := range []string{
		"Clan created: [RS] Red Star.", "[RS] Red Star", "Disband clan", "Owner",
		"Your clan", "1 / 12", "Alice", "Communists",
	} {
		if !strings.Contains(page, want) {
			t.Errorf("social page after clan create missing %q", want)
		}
	}
	if strings.Contains(page, "Leave clan") {
		t.Error("the owner is offered a leave button instead of disband")
	}

	// Bob joins by tag (lowercase); a member gets a leave button, not disband.
	csrf = csrfFor(t, bob, base)
	resp, _ = postForm(t, bob, base+"/social/clan/join", url.Values{"csrf": {csrf}, "tag": {"rs"}})
	page = followGet(t, bob, base, resp)
	for _, want := range []string{"You joined [RS] Red Star.", "[RS] Red Star", "Leave clan", "2 / 12", "Member"} {
		if !strings.Contains(page, want) {
			t.Errorf("member social page missing %q", want)
		}
	}
	if strings.Contains(page, "Disband clan") {
		t.Error("a member is offered a disband button")
	}
	resp = get(t, alice, base+"/social")
	page = body(t, resp)
	for _, want := range []string{"[RS] Red Star", "2 / 12", "Alice", "Bob", "Owner", "Member"} {
		if !strings.Contains(page, want) {
			t.Errorf("owner's roster missing %q", want)
		}
	}

	// A player in a clan cannot create another, and is locked to the clan's faction.
	csrf = csrfFor(t, bob, base)
	resp, _ = postForm(t, bob, base+"/social/clan/create", url.Values{"csrf": {csrf}, "name": {"Blue Star"}, "tag": {"BS"}})
	page = followGet(t, bob, base, resp)
	if !strings.Contains(page, "You are already in a clan. Leave it before joining another.") {
		t.Error("second-clan message missing")
	}
	csrf = csrfFor(t, bob, base)
	resp, _ = postForm(t, bob, base+"/settings/profile", url.Values{"csrf": {csrf}, "faction": {"fascists"}, "gender": {""}, "hobbies": {""}})
	page = followGet(t, bob, base, resp)
	if !strings.Contains(page, "You are in a clan. Leave or disband it before changing faction.") {
		t.Error("faction lock message missing")
	}
	if details, err := st.ProfileDetailsFor(ctx, bobAuth.Account.ID); err != nil || details.Faction != store.FactionCommunists {
		t.Fatalf("faction changed while in a clan: %+v %v", details, err)
	}

	// A player of the other faction cannot join.
	csrf = csrfFor(t, carol, base)
	resp, _ = postForm(t, carol, base+"/social/clan/join", url.Values{"csrf": {csrf}, "tag": {"RS"}})
	page = followGet(t, carol, base, resp)
	if !strings.Contains(page, "You can only join a clan of your own faction.") {
		t.Error("faction mismatch message missing")
	}
	// Carol can create her own fascist clan.
	csrf = csrfFor(t, carol, base)
	resp, _ = postForm(t, carol, base+"/social/clan/create", url.Values{"csrf": {csrf}, "name": {"Axis"}, "tag": {"ax"}})
	page = followGet(t, carol, base, resp)
	if !strings.Contains(page, "Clan created: [AX] Axis.") {
		t.Error("Carol's clan create message missing")
	}

	// A member cannot disband; the owner cannot leave.
	csrf = csrfFor(t, bob, base)
	resp, _ = postForm(t, bob, base+"/social/clan/disband", url.Values{"csrf": {csrf}})
	page = followGet(t, bob, base, resp)
	if !strings.Contains(page, "Only the clan owner can disband it.") {
		t.Error("member disband message missing")
	}
	csrf = csrfFor(t, alice, base)
	resp, _ = postForm(t, alice, base+"/social/clan/leave", url.Values{"csrf": {csrf}})
	page = followGet(t, alice, base, resp)
	if !strings.Contains(page, "You own your clan. Disband it instead of leaving.") {
		t.Error("owner leave message missing")
	}

	// A member leaves; after that they can change faction, and a disband is "not in a clan".
	csrf = csrfFor(t, bob, base)
	resp, _ = postForm(t, bob, base+"/social/clan/leave", url.Values{"csrf": {csrf}})
	page = followGet(t, bob, base, resp)
	if !strings.Contains(page, "You left your clan.") || !strings.Contains(page, "You are not in a clan yet.") {
		t.Error("leave message or empty own-clan state missing")
	}
	if c, err := st.ClanForAccount(ctx, bobAuth.Account.ID); err != nil || c != nil {
		t.Fatalf("clan after leaving: %+v %v", c, err)
	}
	csrf = csrfFor(t, bob, base)
	resp, _ = postForm(t, bob, base+"/social/clan/disband", url.Values{"csrf": {csrf}})
	page = followGet(t, bob, base, resp)
	if !strings.Contains(page, "You are not in a clan.") {
		t.Error("disband by a non-member message missing")
	}
	csrf = csrfFor(t, bob, base)
	resp, _ = postForm(t, bob, base+"/settings/profile", url.Values{"csrf": {csrf}, "faction": {"fascists"}, "gender": {""}, "hobbies": {""}})
	page = followGet(t, bob, base, resp)
	if !strings.Contains(page, "Profile saved.") {
		t.Error("faction change after leaving was refused")
	}
	// Back to the Communists so Bob can rejoin Red Star for the disband check.
	if err := st.SaveProfile(ctx, bobAuth.Account.ID, store.FactionCommunists, "", "", now); err != nil {
		t.Fatal(err)
	}

	// Bob rejoins by clan name; the owner disbands and everyone's membership goes.
	csrf = csrfFor(t, bob, base)
	resp, _ = postForm(t, bob, base+"/social/clan/join", url.Values{"csrf": {csrf}, "tag": {"red star"}})
	page = followGet(t, bob, base, resp)
	if !strings.Contains(page, "You joined [RS] Red Star.") {
		t.Error("join by clan name failed")
	}
	csrf = csrfFor(t, alice, base)
	resp, _ = postForm(t, alice, base+"/social/clan/disband", url.Values{"csrf": {csrf}})
	page = followGet(t, alice, base, resp)
	if !strings.Contains(page, "Clan disbanded.") || !strings.Contains(page, "You are not in a clan yet.") {
		t.Error("disband notice or empty state missing")
	}
	if strings.Contains(page, "[RS]") {
		t.Error("disbanded clan is still listed")
	}
	if !strings.Contains(page, "[AX]") || !strings.Contains(page, "Axis") {
		t.Error("Carol's unrelated clan disappeared")
	}
	for _, id := range []int64{aliceAuth.Account.ID, bobAuth.Account.ID} {
		if c, err := st.ClanForAccount(ctx, id); err != nil || c != nil {
			t.Fatalf("clan after disband for %d: %+v %v", id, c, err)
		}
	}
}

func TestSocialFriendsFlow(t *testing.T) {
	ts, _, st := newTestServer(t)
	base := ts.URL
	ctx := context.Background()
	now := time.Now().Unix()
	alice, aliceAuth := webRegister(t, ts, "Alice")
	bob, bobAuth := webRegister(t, ts, "Bob")
	carol, carolAuth := webRegister(t, ts, "Carol")
	aliceID, bobID, carolID := aliceAuth.Account.ID, bobAuth.Account.ID, carolAuth.Account.ID
	// Bob has a faction and an avatar so his entry in the friends list shows both.
	if err := st.SaveProfile(ctx, bobID, store.FactionFascists, "", "", now); err != nil {
		t.Fatal(err)
	}
	if err := st.SetAvatar(ctx, bobID, webTestPNG(t), now+1); err != nil {
		t.Fatal(err)
	}

	// Missing CSRF: 400 and no request row.
	resp, _ := postForm(t, alice, base+"/social/friends/add", url.Values{"username": {"Bob"}})
	if resp.StatusCode != http.StatusBadRequest {
		t.Errorf("friend add without csrf: %d, want 400", resp.StatusCode)
	}
	if out, err := st.OutgoingFriendRequests(ctx, aliceID); err != nil || len(out) != 0 {
		t.Fatalf("CSRF failure created a request: %+v %v", out, err)
	}

	// Self requests and unknown players are explained.
	csrf := csrfFor(t, alice, base)
	resp, _ = postForm(t, alice, base+"/social/friends/add", url.Values{"csrf": {csrf}, "username": {"Alice"}})
	page := followGet(t, alice, base, resp)
	if !strings.Contains(page, "You cannot add yourself as a friend.") {
		t.Error("self-add message missing")
	}
	csrf = csrfFor(t, alice, base)
	resp, _ = postForm(t, alice, base+"/social/friends/add", url.Values{"csrf": {csrf}, "username": {"Nobody"}})
	page = followGet(t, alice, base, resp)
	if !strings.Contains(page, "No player by that name.") {
		t.Error("unknown-player message missing")
	}

	// Alice adds Bob by username (case-insensitive); the request is outgoing for Alice
	// and incoming for Bob.
	csrf = csrfFor(t, alice, base)
	resp, _ = postForm(t, alice, base+"/social/friends/add", url.Values{"csrf": {csrf}, "username": {"bob"}})
	page = followGet(t, alice, base, resp)
	for _, want := range []string{"Friend request sent to Bob.", "Bob", `action="/social/friends/cancel"`} {
		if !strings.Contains(page, want) {
			t.Errorf("Alice's outgoing request missing %q", want)
		}
	}
	// A duplicate request is idempotent and says so.
	csrf = csrfFor(t, alice, base)
	resp, _ = postForm(t, alice, base+"/social/friends/add", url.Values{"csrf": {csrf}, "username": {"Bob"}})
	page = followGet(t, alice, base, resp)
	if !strings.Contains(page, "You already sent Bob a friend request.") {
		t.Error("duplicate request message missing")
	}
	if out, err := st.OutgoingFriendRequests(ctx, aliceID); err != nil || len(out) != 1 {
		t.Fatalf("duplicate outgoing requests: %+v %v", out, err)
	}
	resp = get(t, bob, base+"/social")
	page = body(t, resp)
	for _, want := range []string{"Alice", `action="/social/friends/accept"`, `action="/social/friends/decline"`} {
		if !strings.Contains(page, want) {
			t.Errorf("Bob's incoming request missing %q", want)
		}
	}

	// Bob accepts: both are friends, requests are gone, and Bob's faction/avatar show up.
	csrf = csrfFor(t, bob, base)
	resp, _ = postForm(t, bob, base+"/social/friends/accept", url.Values{"csrf": {csrf}, "account_id": {fmt.Sprint(aliceID)}})
	page = followGet(t, bob, base, resp)
	if !strings.Contains(page, "Friend request accepted.") || !strings.Contains(page, "Alice") || !strings.Contains(page, "Remove") {
		t.Error("accept notice or friend entry missing")
	}
	resp = get(t, alice, base+"/social")
	page = body(t, resp)
	for _, want := range []string{
		"Bob", "Fascists", `src="/avatars/Bob?v=`, "Remove",
		"No outgoing requests.", "No incoming requests.",
	} {
		if !strings.Contains(page, want) {
			t.Errorf("Alice's friends list missing %q", want)
		}
	}
	// API sees the mutual friendship and empty request lists.
	apiFriend := func() map[string]any {
		t.Helper()
		code, data, raw := fetchSocialAPI(t, base, nil, aliceAuth.Token)
		if code != http.StatusOK {
			t.Fatalf("api social: %d %s", code, raw)
		}
		return data
	}
	data := apiFriend()
	friends, _ := data["friends"].([]any)
	if len(friends) != 1 {
		t.Fatalf("api friends: %+v", data["friends"])
	}
	friend, _ := friends[0].(map[string]any)
	if friend["account_id"] != float64(bobID) || friend["username"] != "Bob" || friend["faction"] != "fascists" ||
		!strings.HasPrefix(fmt.Sprint(friend["avatar_url"]), "/avatars/Bob?v=") {
		t.Fatalf("api friend entry: %+v", friend)
	}
	if in, _ := data["incoming_requests"].([]any); len(in) != 0 {
		t.Fatalf("api incoming after accept: %+v", data["incoming_requests"])
	}
	if out, _ := data["outgoing_requests"].([]any); len(out) != 0 {
		t.Fatalf("api outgoing after accept: %+v", data["outgoing_requests"])
	}

	// Removing a friend deletes both directions and is idempotent.
	csrf = csrfFor(t, alice, base)
	resp, _ = postForm(t, alice, base+"/social/friends/remove", url.Values{"csrf": {csrf}, "account_id": {fmt.Sprint(bobID)}})
	page = followGet(t, alice, base, resp)
	if !strings.Contains(page, "Friend removed.") || !strings.Contains(page, "No friends yet.") {
		t.Error("remove notice or empty friends state missing")
	}
	resp = get(t, bob, base+"/social")
	if page = body(t, resp); !strings.Contains(page, "No friends yet.") {
		t.Error("Bob still has Alice as a friend after removal")
	}
	var rows int
	if err := st.DB().QueryRowContext(ctx, `SELECT COUNT(*) FROM friends`).Scan(&rows); err != nil || rows != 0 {
		t.Fatalf("friends rows after remove: %d %v", rows, err)
	}

	// Decline removes the incoming request without making friends.
	csrf = csrfFor(t, carol, base)
	resp, _ = postForm(t, carol, base+"/social/friends/add", url.Values{"csrf": {csrf}, "username": {"Alice"}})
	if page = followGet(t, carol, base, resp); !strings.Contains(page, "Friend request sent to Alice.") {
		t.Error("Carol's request to Alice not sent")
	}
	csrf = csrfFor(t, alice, base)
	resp, _ = postForm(t, alice, base+"/social/friends/decline", url.Values{"csrf": {csrf}, "account_id": {fmt.Sprint(carolID)}})
	page = followGet(t, alice, base, resp)
	if !strings.Contains(page, "Friend request declined.") || !strings.Contains(page, "No incoming requests.") {
		t.Error("decline notice or empty incoming state missing")
	}
	if out, err := st.OutgoingFriendRequests(ctx, carolID); err != nil || len(out) != 0 {
		t.Fatalf("Carol's outgoing request after decline: %+v %v", out, err)
	}
	if friends, err := st.Friends(ctx, aliceID); err != nil || len(friends) != 0 {
		t.Fatalf("friends after decline: %+v %v", friends, err)
	}

	// A reverse pending request auto-accepts: Bob asks Alice, then Alice asks Bob back.
	csrf = csrfFor(t, bob, base)
	resp, _ = postForm(t, bob, base+"/social/friends/add", url.Values{"csrf": {csrf}, "username": {"Alice"}})
	followGet(t, bob, base, resp)
	csrf = csrfFor(t, alice, base)
	resp, _ = postForm(t, alice, base+"/social/friends/add", url.Values{"csrf": {csrf}, "username": {"Bob"}})
	page = followGet(t, alice, base, resp)
	if !strings.Contains(page, "You and Bob are now friends.") {
		t.Error("auto-accept message missing")
	}
	for _, id := range []int64{aliceID, bobID} {
		friends, err := st.Friends(ctx, id)
		if err != nil || len(friends) != 1 {
			t.Fatalf("friends after auto-accept for %d: %+v %v", id, friends, err)
		}
	}
	for _, id := range []int64{aliceID, bobID} {
		in, _ := st.IncomingFriendRequests(ctx, id)
		out, _ := st.OutgoingFriendRequests(ctx, id)
		if len(in) != 0 || len(out) != 0 {
			t.Fatalf("requests after auto-accept: %+v %+v", in, out)
		}
	}
	// Adding an existing friend is idempotent.
	csrf = csrfFor(t, alice, base)
	resp, _ = postForm(t, alice, base+"/social/friends/add", url.Values{"csrf": {csrf}, "username": {"Bob"}})
	page = followGet(t, alice, base, resp)
	if !strings.Contains(page, "You and Bob are already friends.") {
		t.Error("already-friends message missing")
	}

	// Cancel removes an outgoing request before it is answered.
	csrf = csrfFor(t, carol, base)
	resp, _ = postForm(t, carol, base+"/social/friends/add", url.Values{"csrf": {csrf}, "username": {"Alice"}})
	followGet(t, carol, base, resp)
	csrf = csrfFor(t, carol, base)
	resp, _ = postForm(t, carol, base+"/social/friends/cancel", url.Values{"csrf": {csrf}, "account_id": {fmt.Sprint(aliceID)}})
	page = followGet(t, carol, base, resp)
	if !strings.Contains(page, "Friend request cancelled.") || !strings.Contains(page, "No outgoing requests.") {
		t.Error("cancel notice or empty outgoing state missing")
	}
	if in, err := st.IncomingFriendRequests(ctx, aliceID); err != nil || len(in) != 0 {
		t.Fatalf("incoming after cancel: %+v %v", in, err)
	}
}

func fetchSocialAPI(t *testing.T, base string, client *http.Client, bearer string) (int, map[string]any, string) {
	t.Helper()
	req, err := http.NewRequest("GET", base+"/api/social", nil)
	if err != nil {
		t.Fatal(err)
	}
	if bearer != "" {
		req.Header.Set("Authorization", "Bearer "+bearer)
	}
	hc := client
	if hc == nil {
		hc = http.DefaultClient
	}
	resp, err := hc.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	text := body(t, resp)
	var out map[string]any
	_ = json.Unmarshal([]byte(text), &out)
	return resp.StatusCode, out, text
}

func TestSocialAPIFieldsAndBackwardCompatibility(t *testing.T) {
	ts, _, st := newTestServer(t)
	base := ts.URL
	ctx := context.Background()
	now := time.Now().Unix()
	alice, aliceAuth := webRegister(t, ts, "Alice")
	aliceID := aliceAuth.Account.ID
	bob := registerAccount(t, ts, "Bob", "correct horse battery")
	carol := registerAccount(t, ts, "Carol", "correct horse battery")
	dave := registerAccount(t, ts, "Dave", "correct horse battery")
	eve := registerAccount(t, ts, "Eve", "correct horse battery")

	png := webTestPNG(t)
	// Alice: profile, avatar, a clan with Bob, a friend (Bob), an outgoing request to
	// Carol and an incoming request from Dave.
	must := func(err error) {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
	}
	must(st.SaveProfile(ctx, aliceID, store.FactionCommunists, "she/her", "gathers and music", now))
	must(st.SetAvatar(ctx, aliceID, png, now+1))
	must(st.SaveProfile(ctx, bob.Account.ID, store.FactionCommunists, "", "", now))
	must(st.SetAvatar(ctx, bob.Account.ID, webTestJPEG(), now+2))
	must(st.SaveProfile(ctx, carol.Account.ID, store.FactionFascists, "", "", now))
	must(st.SaveProfile(ctx, dave.Account.ID, "", "", "", now))
	if _, err := st.CreateClan(ctx, aliceID, "Red Star", "RS", now+3); err != nil {
		t.Fatal(err)
	}
	if _, err := st.JoinClan(ctx, bob.Account.ID, "RS", now+4); err != nil {
		t.Fatal(err)
	}
	if out, err := st.SendFriendRequest(ctx, aliceID, bob.Account.ID, now+5); err != nil || out != store.FriendRequestSent {
		t.Fatalf("alice->bob request: %v %v", out, err)
	}
	if err := st.AcceptFriendRequest(ctx, bob.Account.ID, aliceID, now+6); err != nil {
		t.Fatal(err)
	}
	if out, err := st.SendFriendRequest(ctx, aliceID, carol.Account.ID, now+7); err != nil || out != store.FriendRequestSent {
		t.Fatalf("alice->carol request: %v %v", out, err)
	}
	if out, err := st.SendFriendRequest(ctx, dave.Account.ID, aliceID, now+8); err != nil || out != store.FriendRequestSent {
		t.Fatalf("dave->alice request: %v %v", out, err)
	}

	// Unauthenticated is a JSON 401.
	resp := get(t, ts.Client(), base+"/api/social")
	text := body(t, resp)
	if resp.StatusCode != http.StatusUnauthorized || !strings.Contains(text, `"error":"sign in first"`) {
		t.Fatalf("guest /api/social: %d %s", resp.StatusCode, text)
	}

	type socialView struct {
		Account  store.Account         `json:"account"`
		Profile  store.ProfileDetails  `json:"profile"`
		Clan     *store.Clan           `json:"clan"`
		Friends  []store.Friend        `json:"friends"`
		Incoming []store.FriendRequest `json:"incoming_requests"`
		Outgoing []store.FriendRequest `json:"outgoing_requests"`
	}
	// Both the website session cookie and a Bearer token authenticate /api/social.
	sessionResp := get(t, alice, base+"/api/social")
	sessionText := body(t, sessionResp)
	bearerResp, err := http.NewRequest("GET", base+"/api/social", nil)
	if err != nil {
		t.Fatal(err)
	}
	bearerResp.Header.Set("Authorization", "Bearer "+aliceAuth.Token)
	bResp, err := ts.Client().Do(bearerResp)
	if err != nil {
		t.Fatal(err)
	}
	bearerText := body(t, bResp)
	for name, pair := range map[string]struct {
		status int
		text   string
	}{
		"session": {sessionResp.StatusCode, sessionText},
		"bearer":  {bResp.StatusCode, bearerText},
	} {
		if pair.status != http.StatusOK {
			t.Fatalf("%s /api/social: %d %s", name, pair.status, pair.text)
		}
		var view socialView
		if err := json.Unmarshal([]byte(pair.text), &view); err != nil {
			t.Fatalf("%s /api/social JSON: %v: %s", name, err, pair.text)
		}
		if view.Account.Username != "Alice" || view.Profile.Faction != store.FactionCommunists ||
			view.Profile.Gender != "she/her" || view.Profile.Hobbies != "gathers and music" ||
			!regexp.MustCompile(`^/avatars/Alice\?v=\d+$`).MatchString(view.Profile.AvatarURL) {
			t.Fatalf("%s profile: %+v account=%+v", name, view.Profile, view.Account)
		}
		if view.Clan == nil || view.Clan.Name != "Red Star" || view.Clan.Tag != "RS" ||
			view.Clan.Faction != store.FactionCommunists || view.Clan.Role != store.ClanRoleOwner ||
			view.Clan.OwnerID != aliceID || view.Clan.Members != 2 || len(view.Clan.Roster) != 2 {
			t.Fatalf("%s clan: %+v", name, view.Clan)
		}
		if view.Clan.Roster[0].Username != "Alice" || view.Clan.Roster[0].Role != store.ClanRoleOwner ||
			view.Clan.Roster[1].Username != "Bob" || view.Clan.Roster[1].Role != store.ClanRoleMember {
			t.Fatalf("%s roster: %+v", name, view.Clan.Roster)
		}
		if len(view.Friends) != 1 || view.Friends[0].AccountID != bob.Account.ID ||
			view.Friends[0].Username != "Bob" || view.Friends[0].Faction != store.FactionCommunists ||
			!strings.HasPrefix(view.Friends[0].AvatarURL, "/avatars/Bob?v=") || view.Friends[0].Since != now+6 {
			t.Fatalf("%s friends: %+v", name, view.Friends)
		}
		if len(view.Incoming) != 1 || view.Incoming[0].AccountID != dave.Account.ID ||
			view.Incoming[0].Username != "Dave" || view.Incoming[0].Faction != "" || view.Incoming[0].CreatedAt != now+8 {
			t.Fatalf("%s incoming: %+v", name, view.Incoming)
		}
		if len(view.Outgoing) != 1 || view.Outgoing[0].AccountID != carol.Account.ID ||
			view.Outgoing[0].Username != "Carol" || view.Outgoing[0].Faction != store.FactionFascists || view.Outgoing[0].CreatedAt != now+7 {
			t.Fatalf("%s outgoing: %+v", name, view.Outgoing)
		}
	}
	// The JSON shape is what clients will parse.
	for _, want := range []string{
		`"account":{"id":`, `"profile":{"faction":"communists","gender":"she/her","hobbies":"gathers and music","avatar_url":"/avatars/Alice?v=`,
		`"clan":{"id":`, `"roster":[{"account_id":`,
		`"friends":[{"account_id":`, `"incoming_requests":[{"account_id":`, `"outgoing_requests":[{"account_id":`,
	} {
		if !strings.Contains(sessionText, want) {
			t.Errorf("/api/social JSON missing %q: %s", want, sessionText)
		}
	}
	// A player with nothing set gets defaults and empty arrays, never null lists.
	eveCode, _, eveRaw := fetchSocialAPI(t, base, nil, eve.Token)
	if eveCode != http.StatusOK {
		t.Fatalf("Eve /api/social: %d %s", eveCode, eveRaw)
	}
	for _, want := range []string{
		`"profile":{"faction":"","gender":"","hobbies":"","avatar_url":"","updated_at":0}`,
		`"clan":null`, `"friends":[]`, `"incoming_requests":[]`, `"outgoing_requests":[]`,
	} {
		if !strings.Contains(eveRaw, want) {
			t.Errorf("default /api/social JSON missing %q: %s", want, eveRaw)
		}
	}

	// /api/me and /api/players carry the same social fields and keep the old ones.
	type meView struct {
		Account    store.Account         `json:"account"`
		Stats      store.Stats           `json:"stats"`
		Deathmatch store.DeathmatchStats `json:"deathmatch"`
		Faction    string                `json:"faction"`
		Gender     string                `json:"gender"`
		Hobbies    string                `json:"hobbies"`
		AvatarURL  string                `json:"avatar_url"`
		UpdatedAt  int64                 `json:"updated_at"`
		Clan       *store.Clan           `json:"clan"`
		Recent     []store.RecentMatch   `json:"recent"`
	}
	req, _ := http.NewRequest("GET", base+"/api/me", nil)
	req.Header.Set("Authorization", "Bearer "+aliceAuth.Token)
	meResp, err := ts.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	meText := body(t, meResp)
	var me meView
	if err := json.Unmarshal([]byte(meText), &me); err != nil {
		t.Fatalf("/api/me JSON: %v: %s", err, meText)
	}
	if meResp.StatusCode != http.StatusOK || me.Faction != store.FactionCommunists || me.Gender != "she/her" ||
		me.Hobbies != "gathers and music" || !regexp.MustCompile(`^/avatars/Alice\?v=\d+$`).MatchString(me.AvatarURL) ||
		me.UpdatedAt != now || me.Clan == nil || me.Clan.Tag != "RS" || me.Clan.Role != store.ClanRoleOwner {
		t.Fatalf("/api/me: %d %+v clan=%+v", meResp.StatusCode, me, me.Clan)
	}
	for _, want := range []string{`"stats":{`, `"deathmatch":{`, `"recent":`, `"honour_score":`} {
		if !strings.Contains(meText, want) {
			t.Errorf("/api/me lost %q", want)
		}
	}
	resp = get(t, ts.Client(), base+"/api/players/Bob")
	bobText := body(t, resp)
	var bobView meView
	if err := json.Unmarshal([]byte(bobText), &bobView); err != nil {
		t.Fatalf("/api/players/Bob JSON: %v: %s", err, bobText)
	}
	if resp.StatusCode != http.StatusOK || bobView.Faction != store.FactionCommunists ||
		!strings.HasPrefix(bobView.AvatarURL, "/avatars/Bob?v=") ||
		bobView.Clan == nil || bobView.Clan.Tag != "RS" || bobView.Clan.Role != store.ClanRoleMember {
		t.Fatalf("/api/players/Bob: %d %+v clan=%+v", resp.StatusCode, bobView, bobView.Clan)
	}

	// The public player page renders the avatar, faction, gender, hobbies and clan.
	resp = get(t, ts.Client(), base+"/player/Alice")
	page := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("player page: %d", resp.StatusCode)
	}
	for _, want := range []string{
		`<img class="avatar avatar-big avatar-img" src="/avatars/Alice?v=`,
		"Communists", "she/her", "gathers and music",
		"<dt>Clan</dt><dd>[RS] Red Star · Owner</dd>",
		"<dt>Faction</dt><dd>Communists</dd>",
	} {
		if !strings.Contains(page, want) {
			t.Errorf("profile page missing %q", want)
		}
	}

	// Prior JSON APIs stay compatible: the leaderboard still wraps players with account and
	// stats, and the deathmatch endpoint still wraps entries.
	resp = get(t, ts.Client(), base+"/api/leaderboard")
	lbText := body(t, resp)
	if resp.StatusCode != http.StatusOK || !strings.Contains(lbText, `"players":[{"account":{`) || !strings.Contains(lbText, `"stats":{`) || !strings.Contains(lbText, `"honour_score":`) {
		t.Fatalf("leaderboard API compatibility: %d %s", resp.StatusCode, lbText)
	}
	resp = get(t, ts.Client(), base+"/api/deathmatch")
	dmText := body(t, resp)
	if resp.StatusCode != http.StatusOK || !strings.Contains(dmText, `"entries":[]`) {
		t.Fatalf("deathmatch API compatibility: %d %s", resp.StatusCode, dmText)
	}
}
