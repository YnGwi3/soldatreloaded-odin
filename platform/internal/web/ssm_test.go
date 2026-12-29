package web

import (
	"encoding/json"
	"net/http"
	"strings"
	"testing"

	"soldatreloaded/platform/internal/store"
)

type ssmEntryView struct {
	Account store.Account `json:"account"`
	Kills   int           `json:"kills"`
	Deaths  int           `json:"deaths"`
	Rounds  int           `json:"rounds"`
	KDRatio float64       `json:"kd_ratio"`
	Wins    int           `json:"wins"`
	WinRate float64       `json:"win_rate"`
	MMR     int           `json:"mmr"`
}

type ssmListView struct {
	Entries []ssmEntryView `json:"entries"`
}

type ssmProfileView struct {
	Account    store.Account         `json:"account"`
	Stats      store.Stats           `json:"stats"`
	Deathmatch store.DeathmatchStats `json:"deathmatch"`
	Faction    string                `json:"faction"`
	Clan       *store.Clan           `json:"clan"`
	SSM        store.SSMRating       `json:"ssm"`
	Recent     []store.RecentMatch   `json:"recent"`
}

func TestSSMAPILeaderboardAndProfile(t *testing.T) {
	ts, _, st := newTestServer(t)
	base := ts.URL
	guest := ts.Client()

	// --- Empty state before anyone has played ---
	resp := get(t, guest, base+"/api/ssm")
	text := body(t, resp)
	if resp.StatusCode != http.StatusOK || strings.TrimSpace(text) != `{"entries":[]}` {
		t.Fatalf("empty /api/ssm: %d %q", resp.StatusCode, text)
	}
	resp = get(t, guest, base+"/leaderboard/ssm")
	empty := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("empty Super Soldat Mates leaderboard page: %d", resp.StatusCode)
	}
	if strings.Contains(empty, "{{") || strings.Contains(empty, "%!") {
		t.Error("empty Super Soldat Mates leaderboard template output looks unfinished")
	}
	for _, want := range []string{"Leaderboards", "Super Soldat Mates", "No Super Soldat Mates matches yet."} {
		if !strings.Contains(empty, want) {
			t.Errorf("empty Super Soldat Mates leaderboard missing %q", want)
		}
	}

	// --- Seed accounts and the rows the gather server writes ---
	alice := registerAccount(t, ts, "Alice", "correct horse battery")
	bob := registerAccount(t, ts, "Bob", "correct horse battery")
	carol := registerAccount(t, ts, "carol", "correct horse battery")
	dave := registerAccount(t, ts, "dave", "correct horse battery")
	eve := registerAccount(t, ts, "Eve", "correct horse battery")
	frank := registerAccount(t, ts, "Frank", "correct horse battery")
	zero := registerAccount(t, ts, "Zero", "correct horse battery")
	registerAccount(t, ts, "Grace", "correct horse battery")
	exec := func(sql string, args ...any) {
		t.Helper()
		if _, err := st.DB().Exec(sql, args...); err != nil {
			t.Fatalf("%s: %v", sql, err)
		}
	}
	exec(`UPDATE accounts SET mmr = 1250 WHERE id = ?`, bob.Account.ID)
	exec(`UPDATE accounts SET mmr = 900 WHERE id = ?`, alice.Account.ID)
	now := int64(1_800_000_000)
	upsert := `INSERT OR REPLACE INTO ssm_ratings (
		account_id, mmr, mu, sigma, games, wins, losses,
		kills, deaths, damage_dealt, damage_taken, headshots, shots_fired, shots_hit, updated_at)
		VALUES (?, ?, 25.0, 8.333333333333334, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`
	for _, r := range []struct {
		a                       store.Account
		mmr, games, wins, kills int
		deaths                  int
	}{
		{alice.Account, 1080, 3, 2, 18, 6},
		{bob.Account, 1080, 5, 4, 21, 9},
		{carol.Account, 1050, 2, 1, 8, 4},
		{dave.Account, 1000, 2, 1, 7, 2},
		{eve.Account, 1100, 1, 1, 5, 1},
		{frank.Account, 1000, 2, 1, 7, 2},
	} {
		exec(upsert, r.a.ID, r.mmr, r.games, r.wins, r.games-r.wins,
			r.kills, r.deaths, 1000, 500, 2, 40, 15, now+10)
	}
	exec(upsert, zero.Account.ID, 1000, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, now+10)

	// --- /api/ssm: deathmatch-style FFA ordering and career fields ---
	resp = get(t, guest, base+"/api/ssm")
	text = body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/api/ssm: %d %s", resp.StatusCode, text)
	}
	var board ssmListView
	if err := json.Unmarshal([]byte(text), &board); err != nil {
		t.Fatalf("/api/ssm JSON: %v: %s", err, text)
	}
	wantOrder := []string{"Eve", "Bob", "Alice", "carol", "dave", "Frank"}
	if len(board.Entries) != len(wantOrder) {
		t.Fatalf("/api/ssm entries: %d %+v", len(board.Entries), board.Entries)
	}
	for i, want := range wantOrder {
		if board.Entries[i].Account.Username != want {
			t.Fatalf("/api/ssm entry %d: got %q want %q", i, board.Entries[i].Account.Username, want)
		}
	}
	eveEntry := board.Entries[0]
	if eveEntry.MMR != 1100 || eveEntry.Rounds != 1 || eveEntry.Wins != 1 ||
		eveEntry.Kills != 5 || eveEntry.Deaths != 1 || eveEntry.WinRate != 1 || eveEntry.KDRatio != 5 {
		t.Fatalf("Eve entry: %+v", eveEntry)
	}
	bobEntry := board.Entries[1]
	if bobEntry.Account.ID != bob.Account.ID || bobEntry.Account.MMR != 1250 ||
		bobEntry.MMR != 1080 || bobEntry.Rounds != 5 || bobEntry.Wins != 4 ||
		bobEntry.Kills != 21 || bobEntry.Deaths != 9 || bobEntry.WinRate != 4.0/5.0 ||
		bobEntry.KDRatio != 21.0/9.0 {
		t.Fatalf("Bob entry: %+v account=%+v", bobEntry, bobEntry.Account)
	}
	aliceEntry := board.Entries[2]
	if aliceEntry.Account.MMR != 900 || aliceEntry.MMR != 1080 || aliceEntry.Rounds != 3 ||
		aliceEntry.Wins != 2 || aliceEntry.Kills != 18 || aliceEntry.Deaths != 6 ||
		aliceEntry.WinRate != 2.0/3.0 {
		t.Fatalf("Alice entry: %+v account=%+v", aliceEntry, aliceEntry.Account)
	}
	for _, e := range board.Entries {
		if e.Account.Username == "Zero" || e.Account.Username == "Grace" {
			t.Fatalf("unplayed account %s on the Super Soldat Mates board", e.Account.Username)
		}
	}
	for _, want := range []string{
		`"entries":[{"account":{"id":`,
		`"kills":21,"deaths":9,"rounds":5,"kd_ratio":`,
		`"wins":4,"win_rate":0.8,"mmr":1080`,
		`"honour_score":`,
	} {
		if !strings.Contains(text, want) {
			t.Errorf("/api/ssm JSON missing %q: %s", want, text)
		}
	}

	// --- The /ssm URL leads to the Super Soldat Mates table in the leaderboard ---
	resp = get(t, guest, base+"/ssm")
	page := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/ssm page: %d", resp.StatusCode)
	}
	if strings.Contains(page, "{{") || strings.Contains(page, "%!") {
		t.Error("/ssm template output looks unfinished")
	}
	for _, want := range []string{
		"<h2>Super Soldat Mates</h2>",
		"<th class=\"num\">MMR</th>", "<th class=\"num\">Wins</th>",
		"<th class=\"num\">Rounds</th>", "<th class=\"num\">Win%</th>",
		"<th class=\"num\">Kills</th>", "<th class=\"num\">Deaths</th>",
		"<th class=\"num\">K/D</th>",
		">100.0%<", ">80.0%<", ">66.7%<", ">50.0%<",
		">1100<", ">1080<", ">1050<",
		"/player/Eve", "/player/Bob", "/player/Alice", "/player/carol", "/player/dave", "/player/Frank",
	} {
		if !strings.Contains(page, want) {
			t.Errorf("Super Soldat Mates page missing %q", want)
		}
	}
	ssmAt := strings.Index(page, `id="super-soldat-mates"`)
	if ssmAt < 0 {
		t.Fatal("leaderboard has no Super Soldat Mates section")
	}
	ssmPage := page[ssmAt:]
	if strings.Contains(ssmPage, "/player/Zero") || strings.Contains(ssmPage, "/player/Grace") {
		t.Error("the Super Soldat Mates table lists an account that has not played")
	}
	order := []string{"Eve", "Bob", "Alice", "carol", "dave", "Frank"}
	last := -1
	for _, name := range order {
		at := strings.Index(ssmPage, `href="/player/`+name+`"`)
		if at < 0 || at < last {
			t.Fatalf("Super Soldat Mates rank order broken at %s (%d after %d)", name, at, last)
		}
		last = at
	}

	// --- Profile page: SSM career when rounds > 0, empty line otherwise ---
	resp = get(t, guest, base+"/player/Alice")
	profilePage := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/player/Alice: %d", resp.StatusCode)
	}
	for _, want := range []string{
		"<h2>Super Soldat Mates</h2>", "Super Soldat Mates MMR", ">1080<",
		"Rounds played", "66.7% win rate", "18 kills", "6 deaths",
	} {
		if !strings.Contains(profilePage, want) {
			t.Errorf("/player/Alice SSM section missing %q", want)
		}
	}
	if strings.Contains(profilePage, "No Super Soldat Mates matches yet.") {
		t.Error("/player/Alice shows the no-SSM-matches line")
	}
	for _, account := range []struct {
		name string
		acc  store.Account
	}{{"Grace", store.Account{}}, {"Zero", zero.Account}} {
		resp = get(t, guest, base+"/player/"+account.name)
		page := body(t, resp)
		if resp.StatusCode != http.StatusOK || !strings.Contains(page, "No Super Soldat Mates matches yet.") {
			t.Errorf("/player/%s: %d missing no-SSM-matches line", account.name, resp.StatusCode)
		}
		if strings.Contains(page, "Super Soldat Mates MMR") {
			t.Errorf("/player/%s shows SSM metrics without rounds", account.name)
		}
	}
	resp = get(t, guest, base+"/player/Bob")
	bobPage := body(t, resp)
	for _, want := range []string{"<h2>Super Soldat Mates</h2>", ">1080<", "80.0% win rate", "21 kills"} {
		if !strings.Contains(bobPage, want) {
			t.Errorf("/player/Bob SSM section missing %q", want)
		}
	}

	// --- Profile JSON: the ssm career block, same shape as deathmatch ---
	aliceWant := store.SSMRating{
		Rounds: 3, Kills: 18, Deaths: 6, Wins: 2,
		DamageDealt: 1000, DamageTaken: 500, Headshots: 2, ShotsFired: 40, ShotsHit: 15,
		KDRatio: 3, WinRate: 2.0 / 3.0, DamageRatio: 2,
		Accuracy: 15.0 / 40.0, HeadshotRatio: 2.0 / 15.0, MMR: 1080,
	}
	resp = get(t, guest, base+"/api/players/Alice")
	text = body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/api/players/Alice: %d %s", resp.StatusCode, text)
	}
	var aliceProfile ssmProfileView
	if err := json.Unmarshal([]byte(text), &aliceProfile); err != nil {
		t.Fatalf("/api/players/Alice JSON: %v: %s", err, text)
	}
	if aliceProfile.Account.Username != "Alice" || aliceProfile.SSM != aliceWant {
		t.Fatalf("/api/players/Alice ssm: %+v account=%+v", aliceProfile.SSM, aliceProfile.Account)
	}
	for _, want := range []string{
		`"ssm":{"rounds":3,"kills":18,"deaths":6,"wins":2`,
		`"account":{`, `"stats":{`, `"deathmatch":{`, `"recent":`,
	} {
		if !strings.Contains(text, want) {
			t.Errorf("/api/players/Alice JSON missing %q: %s", want, text)
		}
	}
	resp = get(t, guest, base+"/api/players/Grace")
	graceText := body(t, resp)
	var graceProfile ssmProfileView
	if err := json.Unmarshal([]byte(graceText), &graceProfile); err != nil {
		t.Fatalf("/api/players/Grace JSON: %v: %s", err, graceText)
	}
	if resp.StatusCode != http.StatusOK || graceProfile.SSM != (store.SSMRating{MMR: 1000}) ||
		!strings.Contains(graceText, `"ssm":{"rounds":0,"kills":0,"deaths":0,"wins":0`) {
		t.Fatalf("/api/players/Grace ssm: %d %+v %s", resp.StatusCode, graceProfile.SSM, graceText)
	}
	req, _ := http.NewRequest("GET", base+"/api/me", nil)
	req.Header.Set("Authorization", "Bearer "+alice.Token)
	meResp, err := guest.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	meText := body(t, meResp)
	if meResp.StatusCode != http.StatusOK || !strings.Contains(meText, `"ssm":{"rounds":3,"kills":18,"deaths":6,"wins":2`) {
		t.Fatalf("/api/me ssm: %d %s", meResp.StatusCode, meText)
	}

	// --- Nav, footer and the ssm leaderboard tab ---
	resp = get(t, guest, base+"/")
	home := body(t, resp)
	if strings.Contains(home, `href="/super-soldat-mates"`) {
		t.Error("home page still has a dedicated Super Soldat Mates tab")
	}
	if strings.Contains(home, `href="/ssm"`) {
		t.Error("home page still has an /ssm tab")
	}
	resp = get(t, guest, base+"/leaderboard/ssm")
	lbPage := body(t, resp)
	for _, want := range []string{
		"Super Soldat Mates", ">1100<", "/player/Eve", "/player/Bob",
	} {
		if !strings.Contains(lbPage, want) {
			t.Errorf("/leaderboard/ssm missing Super Soldat Mates entry %q", want)
		}
	}
	if !strings.Contains(lbPage, `class="heat-btn is-active" href="/leaderboard/ssm" aria-current="page">ssm</a>`) {
		t.Error("/leaderboard/ssm does not mark the ssm tab active")
	}
	if strings.Contains(lbPage, `id="gather"`) || strings.Contains(lbPage, `id="deathmatch"`) {
		t.Error("/leaderboard/ssm also rendered another leaderboard board")
	}

	// --- Existing APIs stay compatible ---
	resp = get(t, guest, base+"/api/leaderboard")
	lb := body(t, resp)
	if resp.StatusCode != http.StatusOK || !strings.Contains(lb, `"players":[]`) {
		t.Errorf("/api/leaderboard: %d", resp.StatusCode)
	}
	resp = get(t, guest, base+"/api/deathmatch")
	dm := body(t, resp)
	if resp.StatusCode != http.StatusOK || !strings.Contains(dm, `"entries":[]`) {
		t.Errorf("/api/deathmatch: %d %s", resp.StatusCode, dm)
	}
}
