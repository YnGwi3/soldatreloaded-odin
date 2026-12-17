package web

import (
	"encoding/json"
	"net/http"
	"strings"
	"testing"

	"soldatreloaded/platform/internal/store"
)

type ssf3EntryView struct {
	Account store.Account `json:"account"`
	MMR     int           `json:"mmr"`
	Games   int           `json:"games"`
	Wins    int           `json:"wins"`
	Losses  int           `json:"losses"`
	WinRate float64       `json:"win_rate"`
}

type ssf3ListView struct {
	Entries []ssf3EntryView `json:"entries"`
}

type ssf3ProfileView struct {
	Account    store.Account         `json:"account"`
	Stats      store.Stats           `json:"stats"`
	Deathmatch store.DeathmatchStats `json:"deathmatch"`
	Faction    string                `json:"faction"`
	Clan       *store.Clan           `json:"clan"`
	SSF3       store.SSF3Rating      `json:"ssf3"`
	Recent     []store.RecentMatch   `json:"recent"`
}

func TestSSF3APILeaderboardAndProfile(t *testing.T) {
	ts, _, st := newTestServer(t)
	base := ts.URL
	guest := ts.Client()

	// --- Empty state before anyone has played ---
	resp := get(t, guest, base+"/api/ssf3")
	text := body(t, resp)
	if resp.StatusCode != http.StatusOK || strings.TrimSpace(text) != `{"entries":[]}` {
		t.Fatalf("empty /api/ssf3: %d %q", resp.StatusCode, text)
	}
	resp = get(t, guest, base+"/ssf3")
	empty := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("empty /ssf3 page: %d", resp.StatusCode)
	}
	if strings.Contains(empty, "{{") || strings.Contains(empty, "%!") {
		t.Error("empty /ssf3 template output looks unfinished")
	}
	for _, want := range []string{
		"<title>SSF3 — Soldat Reloaded</title>",
		"<h1>SSF3 leaderboard</h1>",
		`<a href="/ssf3" aria-current="page">SSF3</a>`,
		"Street Fighter 3", "separate", "gather MMR",
		"No SSF3 matches yet.",
	} {
		if !strings.Contains(empty, want) {
			t.Errorf("empty /ssf3 missing %q", want)
		}
	}

	// --- Seed accounts and the rows the gather server writes ---
	alice := registerAccount(t, ts, "Alice", "correct horse battery")
	bob := registerAccount(t, ts, "Bob", "correct horse battery")
	carol := registerAccount(t, ts, "carol", "correct horse battery")
	dave := registerAccount(t, ts, "dave", "correct horse battery")
	eve := registerAccount(t, ts, "Eve", "correct horse battery")
	frank := registerAccount(t, ts, "Frank", "correct horse battery")
	registerAccount(t, ts, "Zero", "correct horse battery")
	registerAccount(t, ts, "Grace", "correct horse battery")
	exec := func(sql string, args ...any) {
		t.Helper()
		if _, err := st.DB().Exec(sql, args...); err != nil {
			t.Fatalf("%s: %v", sql, err)
		}
	}
	// Gather MMR is deliberately different from SSF3 MMR to prove the two ratings are
	// separate.
	exec(`UPDATE accounts SET mmr = 1250 WHERE id = ?`, bob.Account.ID)
	exec(`UPDATE accounts SET mmr = 900 WHERE id = ?`, alice.Account.ID)
	now := int64(1_800_000_000)
	upsert := `INSERT INTO ssf3_ratings (account_id, mmr, games, wins, losses, updated_at) VALUES (?, ?, ?, ?, ?, ?)
		ON CONFLICT(account_id) DO UPDATE SET
			mmr = excluded.mmr, games = excluded.games,
			wins = excluded.wins, losses = excluded.losses, updated_at = excluded.updated_at`
	for _, r := range []struct {
		a            store.Account
		mmr, games   int
		wins, losses int
	}{
		{alice.Account, 1080, 3, 2, 1},
		{bob.Account, 1080, 5, 4, 1},
		{carol.Account, 1050, 2, 1, 1},
		{dave.Account, 1000, 2, 1, 1},
		{eve.Account, 1100, 1, 1, 0},
		{frank.Account, 1000, 2, 1, 1},
	} {
		exec(upsert, r.a.ID, r.mmr, r.games, r.wins, r.losses, now+10)
	}
	// A row with games = 0 is not on the board either.
	var zeroID int64
	if err := st.DB().QueryRow(`SELECT id FROM accounts WHERE username = 'Zero'`).Scan(&zeroID); err != nil {
		t.Fatal(err)
	}
	exec(upsert, zeroID, 1000, 0, 0, 0, now+10)
	// A completed match row as the server writes it in the same transaction (K=32).
	exec(`INSERT INTO ssf3_matches (winner_account_id, loser_account_id, winner_fighter, loser_fighter,
			winner_mmr_before, winner_mmr_after, loser_mmr_before, loser_mmr_after, winner_rounds, loser_rounds, ended_at)
		VALUES (?, ?, 'Ryu', 'Ken', 1084, 1100, 1066, 1050, 2, 1, ?)`,
		eve.Account.ID, carol.Account.ID, now+500)

	// --- /api/ssf3: rating order, account fields, separate MMR, games > 0 only ---
	resp = get(t, guest, base+"/api/ssf3")
	text = body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/api/ssf3: %d %s", resp.StatusCode, text)
	}
	var board ssf3ListView
	if err := json.Unmarshal([]byte(text), &board); err != nil {
		t.Fatalf("/api/ssf3 JSON: %v: %s", err, text)
	}
	wantOrder := []string{"Eve", "Bob", "Alice", "carol", "dave", "Frank"}
	if len(board.Entries) != len(wantOrder) {
		t.Fatalf("/api/ssf3 entries: %d %+v", len(board.Entries), board.Entries)
	}
	for i, want := range wantOrder {
		if board.Entries[i].Account.Username != want {
			t.Fatalf("/api/ssf3 entry %d: got %q want %q", i, board.Entries[i].Account.Username, want)
		}
	}
	eveEntry := board.Entries[0]
	if eveEntry.MMR != 1100 || eveEntry.Games != 1 || eveEntry.Wins != 1 || eveEntry.Losses != 0 || eveEntry.WinRate != 1 {
		t.Fatalf("Eve entry: %+v", eveEntry)
	}
	bobEntry := board.Entries[1]
	if bobEntry.Account.ID != bob.Account.ID || bobEntry.Account.MMR != 1250 || // gather MMR, not SSF3
		bobEntry.MMR != 1080 || bobEntry.Games != 5 || bobEntry.Wins != 4 || bobEntry.Losses != 1 || bobEntry.WinRate != 4.0/5.0 {
		t.Fatalf("Bob entry: %+v account=%+v", bobEntry, bobEntry.Account)
	}
	aliceEntry := board.Entries[2]
	if aliceEntry.Account.MMR != 900 || aliceEntry.MMR != 1080 || aliceEntry.Games != 3 ||
		aliceEntry.Wins != 2 || aliceEntry.Losses != 1 || aliceEntry.WinRate != 2.0/3.0 {
		t.Fatalf("Alice entry: %+v account=%+v", aliceEntry, aliceEntry.Account)
	}
	// Zero (row, games=0) and Grace (no row) are absent.
	for _, e := range board.Entries {
		if e.Account.Username == "Zero" || e.Account.Username == "Grace" {
			t.Fatalf("unplayed account %s on the SSF3 board", e.Account.Username)
		}
	}
	for _, want := range []string{
		`"entries":[{"account":{"id":`,
		`"mmr":1080,"games":5,"wins":4,"losses":1,"win_rate":0.8`,
		`"honour_score":`,
	} {
		if !strings.Contains(text, want) {
			t.Errorf("/api/ssf3 JSON missing %q: %s", want, text)
		}
	}

	// --- Public /ssf3 page ---
	resp = get(t, guest, base+"/ssf3")
	page := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/ssf3 page: %d", resp.StatusCode)
	}
	if strings.Contains(page, "{{") || strings.Contains(page, "%!") {
		t.Error("/ssf3 template output looks unfinished")
	}
	for _, want := range []string{
		"<title>SSF3 — Soldat Reloaded</title>",
		"<h1>SSF3 leaderboard</h1>",
		`<a href="/ssf3" aria-current="page">SSF3</a>`,
		"Street Fighter 3", "separate", "gather MMR", "1000", "K=32",
		"<th class=\"num\">MMR</th>", "<th class=\"num\">Games</th>",
		"<th class=\"num\">W–L</th>", "<th class=\"num\">Win rate</th>",
		">100.0%<", ">80.0%<", ">66.7%<", ">50.0%<",
		">4–1<", ">2–1<", ">1–0<", ">1–1<",
		">1100<", ">1080<", ">1050<",
		"/player/Eve", "/player/Bob", "/player/Alice", "/player/carol", "/player/dave", "/player/Frank",
		"Only players who have finished at least one SSF3 match",
	} {
		if !strings.Contains(page, want) {
			t.Errorf("/ssf3 page missing %q", want)
		}
	}
	if strings.Contains(page, "/player/Zero") || strings.Contains(page, "/player/Grace") {
		t.Error("/ssf3 page lists an account that has not played")
	}
	// Rank order: Eve, Bob, Alice, carol, dave, Frank.
	order := []string{"Eve", "Bob", "Alice", "carol", "dave", "Frank"}
	last := -1
	for _, name := range order {
		at := strings.Index(page, `href="/player/`+name+`"`)
		if at < 0 || at < last {
			t.Fatalf("/ssf3 rank order broken at %s (%d after %d)", name, at, last)
		}
		last = at
	}

	// --- Profile page: SSF3 record when games > 0, subtle line otherwise ---
	resp = get(t, guest, base+"/player/Alice")
	profilePage := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/player/Alice: %d", resp.StatusCode)
	}
	for _, want := range []string{
		"<h2>SSF3</h2>", "SSF3 MMR", ">1080<", "Separate from gather MMR",
		"Games played", ">66.7%<", ">2–1<", `href="/ssf3"`,
	} {
		if !strings.Contains(profilePage, want) {
			t.Errorf("/player/Alice SSF3 section missing %q", want)
		}
	}
	if strings.Contains(profilePage, "No SSF3 games yet.") {
		t.Error("/player/Alice shows the no-SSF3-games line")
	}
	for _, name := range []string{"Grace", "Zero"} {
		resp = get(t, guest, base+"/player/"+name)
		page := body(t, resp)
		if resp.StatusCode != http.StatusOK || !strings.Contains(page, "No SSF3 games yet.") {
			t.Errorf("/player/%s: %d missing no-SSF3-games line", name, resp.StatusCode)
		}
		if strings.Contains(page, "SSF3 MMR") {
			t.Errorf("/player/%s shows SSF3 metrics without games", name)
		}
	}
	resp = get(t, guest, base+"/player/Bob")
	bobPage := body(t, resp)
	for _, want := range []string{"<h2>SSF3</h2>", ">1080<", ">80.0%<", ">4–1<"} {
		if !strings.Contains(bobPage, want) {
			t.Errorf("/player/Bob SSF3 section missing %q", want)
		}
	}

	// --- Profile JSON: ssf3 block plus all the old fields ---
	resp = get(t, guest, base+"/api/players/Alice")
	text = body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/api/players/Alice: %d %s", resp.StatusCode, text)
	}
	var aliceProfile ssf3ProfileView
	if err := json.Unmarshal([]byte(text), &aliceProfile); err != nil {
		t.Fatalf("/api/players/Alice JSON: %v: %s", err, text)
	}
	if aliceProfile.Account.Username != "Alice" || aliceProfile.SSF3 != (store.SSF3Rating{MMR: 1080, Games: 3, Wins: 2, Losses: 1, WinRate: 2.0 / 3.0}) {
		t.Fatalf("/api/players/Alice ssf3: %+v account=%+v", aliceProfile.SSF3, aliceProfile.Account)
	}
	for _, want := range []string{
		`"ssf3":{"mmr":1080,"games":3,"wins":2,"losses":1,"win_rate":`,
		`"account":{`, `"stats":{`, `"deathmatch":{`, `"recent":`,
	} {
		if !strings.Contains(text, want) {
			t.Errorf("/api/players/Alice JSON missing %q: %s", want, text)
		}
	}
	resp = get(t, guest, base+"/api/players/Grace")
	graceText := body(t, resp)
	var graceProfile ssf3ProfileView
	if err := json.Unmarshal([]byte(graceText), &graceProfile); err != nil {
		t.Fatalf("/api/players/Grace JSON: %v: %s", err, graceText)
	}
	if resp.StatusCode != http.StatusOK || graceProfile.SSF3 != (store.SSF3Rating{MMR: 1000}) ||
		!strings.Contains(graceText, `"ssf3":{"mmr":1000,"games":0,"wins":0,"losses":0,"win_rate":0}`) {
		t.Fatalf("/api/players/Grace ssf3: %d %+v %s", resp.StatusCode, graceProfile.SSF3, graceText)
	}
	// /api/me carries the same block for the signed-in player.
	req, _ := http.NewRequest("GET", base+"/api/me", nil)
	req.Header.Set("Authorization", "Bearer "+alice.Token)
	meResp, err := guest.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	meText := body(t, meResp)
	if meResp.StatusCode != http.StatusOK || !strings.Contains(meText, `"ssf3":{"mmr":1080,"games":3,"wins":2,"losses":1,"win_rate":`) {
		t.Fatalf("/api/me ssf3: %d %s", meResp.StatusCode, meText)
	}

	// --- Nav and footer ---
	resp = get(t, guest, base+"/")
	home := body(t, resp)
	if got := strings.Count(home, `href="/ssf3"`); got != 2 {
		t.Errorf("home page has %d SSF3 links, want header and footer", got)
	}
	lbAt := strings.Index(home, `href="/leaderboard"`)
	ssf3At := strings.Index(home, `href="/ssf3"`)
	clansAt := strings.Index(home, `href="/clans"`)
	factionsAt := strings.Index(home, `href="/factions"`)
	socialAt := strings.Index(home, `href="/social"`)
	if !(lbAt >= 0 && lbAt < ssf3At && ssf3At < clansAt && clansAt < factionsAt && factionsAt < socialAt) {
		t.Errorf("nav order: leaderboard=%d ssf3=%d clans=%d factions=%d social=%d", lbAt, ssf3At, clansAt, factionsAt, socialAt)
	}
	if strings.Contains(home, `aria-current="page">SSF3`) {
		t.Error("home page marks SSF3 as the current page")
	}
	resp = get(t, guest, base+"/leaderboard")
	lbPage := body(t, resp)
	if !strings.Contains(lbPage, `href="/ssf3"`) || strings.Contains(lbPage, `aria-current="page">SSF3`) {
		t.Error("leaderboard page SSF3 link/current marker is wrong")
	}

	// --- Existing APIs stay compatible ---
	resp = get(t, guest, base+"/api/leaderboard")
	lb := body(t, resp)
	if resp.StatusCode != http.StatusOK || !strings.Contains(lb, `"players":[{`) || !strings.Contains(lb, `"honour_score":`) {
		t.Errorf("/api/leaderboard: %d", resp.StatusCode)
	}
	resp = get(t, guest, base+"/api/deathmatch")
	dm := body(t, resp)
	if resp.StatusCode != http.StatusOK || !strings.Contains(dm, `"entries":[]`) {
		t.Errorf("/api/deathmatch: %d %s", resp.StatusCode, dm)
	}
}
