package web

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"
	"testing"

	"soldatreloaded/platform/internal/store"
)

// seedWebLeaderboard writes one completed gather whose MMR, score and honour orders are
// all different:
//
//	MMR:    Ghost (1500), Bravo (1400), Cedar (1200), Ace (1000)
//	score:  Ace, Cedar, Bravo, Ghost (Ghost has no counted round, so goes last)
//	honour: Cedar (+2), Bravo (+1), Ghost (0), Ace (-2)
//
// Lurker never played a gather and must never appear.
func seedWebLeaderboard(t *testing.T, st *store.Store) map[string]store.Account {
	t.Helper()
	ctx := context.Background()
	now := int64(1_800_000_000)
	type seed struct {
		name      string
		team      string
		mmr       int
		counted   bool
		kills     int
		deaths    int
		damage    int
		taken     int
		captures  int
		clean     int
		grabs     int
		throws    int
		returns   int
		carry     int
		carrier   int
		covering  int
		returnVal float64
	}
	seeds := []seed{
		{name: "Ace", team: "alpha", mmr: 1000, counted: true, kills: 12, deaths: 2, damage: 900, taken: 200,
			captures: 3, clean: 2, grabs: 4, throws: 1, returns: 2, carry: 100, carrier: 1, covering: 2, returnVal: 1.0},
		{name: "Cedar", team: "alpha", mmr: 1200, counted: true, kills: 7, deaths: 5, damage: 500, taken: 350,
			captures: 1, grabs: 2, returns: 1, carry: 30, covering: 1, returnVal: 0.2},
		{name: "Bravo", team: "bravo", mmr: 1400, counted: true, kills: 2, deaths: 9, damage: 150, taken: 500},
		{name: "Ghost", team: "bravo", mmr: 1500},
	}
	accounts := make(map[string]store.Account, len(seeds))
	for _, s := range seeds {
		a, err := st.CreateAccount(ctx, s.name, "hash", now)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := st.DB().ExecContext(ctx, `UPDATE accounts SET mmr = ? WHERE id = ?`, s.mmr, a.ID); err != nil {
			t.Fatal(err)
		}
		a.MMR = s.mmr
		accounts[s.name] = a
	}
	if _, err := st.CreateAccount(ctx, "Lurker", "hash", now); err != nil {
		t.Fatal(err)
	}
	exec := func(sql string, args ...any) {
		t.Helper()
		if _, err := st.DB().ExecContext(ctx, sql, args...); err != nil {
			t.Fatalf("%s: %v", sql, err)
		}
	}
	exec(`INSERT INTO matches (id, started_at, ended_at, status, alpha_wins, bravo_wins, maps_played, winner_team) VALUES (1, ?, ?, 'completed', 1, 0, 1, 'alpha')`, now, now+1200)
	for _, s := range seeds {
		exec(`INSERT INTO match_players (match_id, account_id, username, team, captain, mmr_before, mmr_after) VALUES (1, ?, ?, ?, 0, ?, ?)`,
			accounts[s.name].ID, s.name, s.team, s.mmr, s.mmr)
	}
	exec(`INSERT INTO match_maps (match_id, map_number, map_name, pick_team, pick_kind, winner_team, alpha_caps, bravo_caps, duration_seconds, ended_at) VALUES (1, 1, 'ctf_Guardian', 'alpha', 'pick', 'alpha', 5, 3, 600, ?)`, now+600)
	for _, s := range seeds {
		if !s.counted {
			continue
		}
		exec(`INSERT INTO player_map_stats
			(match_id, map_number, account_id, team, kills, deaths, assists, damage_dealt, damage_taken,
			 captures, flag_grabs, flag_returns, flag_drops, flag_throws, headshots, shots_fired, shots_hit,
			 clean_caps, flag_carry_seconds, carrier_kills, covering_kills, return_value)
			VALUES (1, 1, ?, ?, ?, ?, 0, ?, ?, ?, ?, ?, 0, ?, 0, 20, 10, ?, ?, ?, ?, ?)`,
			accounts[s.name].ID, s.team, s.kills, s.deaths, s.damage, s.taken,
			s.captures, s.grabs, s.returns, s.throws, s.clean, s.carry, s.carrier, s.covering, s.returnVal)
	}
	// Cedar +2, Bravo +1, Ace -2.
	votes := []struct{ voter, target, kind string }{
		{"Ace", "Cedar", "honour"},
		{"Bravo", "Cedar", "honour"},
		{"Cedar", "Bravo", "honour"},
		{"Bravo", "Ace", "dishonour"},
		{"Cedar", "Ace", "dishonour"},
	}
	for i, v := range votes {
		exec(`INSERT INTO gather_honours (match_id, voter_account_id, target_account_id, kind, created_at) VALUES (1, ?, ?, ?, ?)`,
			accounts[v.voter].ID, accounts[v.target].ID, v.kind, now+1800+int64(i))
	}
	return accounts
}

var leaderboardSortLabels = map[string]string{"mmr": "MMR", "score": "Score", "honour": "Honour"}

func assertActiveSort(t *testing.T, page, sortKey string) {
	t.Helper()
	for _, key := range []string{"mmr", "score", "honour"} {
		active := strings.Contains(page, `class="heat-btn is-active" href="/leaderboard?sort=`+key+`"`)
		if key == sortKey && !active {
			t.Errorf("sort %q control is not marked active", key)
		}
		if key != sortKey && active {
			t.Errorf("sort %q control is active while %q is selected", key, sortKey)
		}
	}
	if !strings.Contains(page, `aria-current="true">`+leaderboardSortLabels[sortKey]+`</a>`) {
		t.Errorf("active sort %q is missing aria-current", sortKey)
	}
}

func assertGatherPlayerOrder(t *testing.T, page, label string, names ...string) {
	t.Helper()
	start := strings.Index(page, `id="gather"`)
	end := strings.Index(page, `<footer class="site-footer">`)
	if start < 0 || end < 0 || end <= start {
		t.Fatalf("%s: could not find the gather section", label)
	}
	section := page[start:end]
	if got := strings.Count(section, `href="/player/`); got != len(names) {
		t.Errorf("%s: gather section lists %d players, want %d", label, got, len(names))
	}
	last := -1
	for _, name := range names {
		at := strings.Index(section, `href="/player/`+name+`"`)
		if at < 0 {
			t.Fatalf("%s: player %s missing from the gather table", label, name)
		}
		if at <= last {
			t.Errorf("%s: player %s is out of order", label, name)
		}
		last = at
	}
}

func TestLeaderboardPageSortControlAndOrder(t *testing.T) {
	ts, _, st := newTestServer(t)
	client := ts.Client()
	seedWebLeaderboard(t, st)

	mmrOrder := []string{"Ghost", "Bravo", "Cedar", "Ace"}
	scoreOrder := []string{"Ace", "Cedar", "Bravo", "Ghost"}
	honourOrder := []string{"Cedar", "Bravo", "Ghost", "Ace"}
	cases := []struct {
		name    string
		query   string
		sortKey string
		order   []string
		notes   []string
	}{
		{"default", "", "mmr", mmrOrder, []string{"Ordered by <strong>MMR</strong>."}},
		{"mmr", "?sort=mmr", "mmr", mmrOrder, []string{"Ordered by <strong>MMR</strong>."}},
		{"score", "?sort=score", "score", scoreOrder, []string{
			"Ordered by <strong>Score</strong>, highest first",
			"players without a counted round are listed last",
			"Ties go to higher <strong>MMR</strong>, then username",
		}},
		{"honour", "?sort=honour", "honour", honourOrder, []string{
			"Ordered by <strong>Honour</strong> score, highest first (negative scores rank below zero)",
		}},
		{"mixed case honour", "?sort=HONOUR", "honour", honourOrder, []string{"Ordered by <strong>Honour</strong>"}},
		{"unknown falls back to mmr", "?sort=bogus", "mmr", mmrOrder, []string{"Ordered by <strong>MMR</strong>."}},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			resp := get(t, client, ts.URL+"/leaderboard"+tc.query)
			page := body(t, resp)
			if resp.StatusCode != http.StatusOK {
				t.Fatalf("/leaderboard%s: %d", tc.query, resp.StatusCode)
			}
			if !strings.Contains(page, `aria-label="Sort the gather leaderboard"`) || !strings.Contains(page, "Sort by") {
				t.Error("page is missing the visible sort control group")
			}
			for _, label := range []string{"MMR", "Score", "Honour"} {
				if !strings.Contains(page, ">"+label+"</a>") {
					t.Errorf("sort control missing the %q link label", label)
				}
			}
			for _, want := range []string{
				`href="/leaderboard?sort=mmr"`,
				`href="/leaderboard?sort=score"`,
				`href="/leaderboard?sort=honour"`,
			} {
				if !strings.Contains(page, want) {
					t.Errorf("sort control missing %q", want)
				}
			}
			assertActiveSort(t, page, tc.sortKey)
			for _, want := range tc.notes {
				if !strings.Contains(page, want) {
					t.Errorf("ordering note missing %q", want)
				}
			}
			assertGatherPlayerOrder(t, page, tc.name, tc.order...)
		})
	}

	// The page also honours ?limit= (default 50, clamped 1..200) alongside ?sort=.
	resp := get(t, client, ts.URL+"/leaderboard?sort=score&limit=2")
	page := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/leaderboard?sort=score&limit=2: %d", resp.StatusCode)
	}
	assertActiveSort(t, page, "score")
	assertGatherPlayerOrder(t, page, "score with limit 2", "Ace", "Cedar")
}

func TestLeaderboardPrivacyKeepsOnlyPublicMMRAndHonour(t *testing.T) {
	ts, _, st := newTestServer(t)
	accounts := seedWebLeaderboard(t, st)
	if err := st.SetProfilePrivacy(context.Background(), accounts["Cedar"].ID, store.PrivacyPrivate); err != nil {
		t.Fatal(err)
	}
	guest := ts.Client()

	resp := get(t, guest, ts.URL+"/leaderboard")
	page := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/leaderboard: %d", resp.StatusCode)
	}
	rowAt := strings.Index(page, `href="/player/Cedar"`)
	if rowAt < 0 {
		t.Fatal("private Cedar row not found")
	}
	rowStart := strings.LastIndex(page[:rowAt], "<tr")
	rowEnd := strings.Index(page[rowAt:], "</tr>")
	if rowStart < 0 || rowEnd < 0 {
		t.Fatal("private Cedar row not found")
	}
	row := page[rowStart : rowAt+rowEnd]
	for _, want := range []string{">1200</td>", ">2</td>", "privacy-lock"} {
		if !strings.Contains(row, want) {
			t.Errorf("private leaderboard row missing %q: %s", want, row)
		}
	}

	resp = get(t, guest, ts.URL+"/api/leaderboard")
	apiText := body(t, resp)
	var board leaderboardResponse
	if err := json.Unmarshal([]byte(apiText), &board); err != nil {
		t.Fatalf("decode leaderboard API: %v: %s", err, apiText)
	}
	var hidden *leaderEntry
	for i := range board.Players {
		if board.Players[i].Account.Username == "Cedar" {
			hidden = &board.Players[i]
			break
		}
	}
	if hidden == nil || !hidden.Private || hidden.Account.MMR != 1200 || hidden.Account.HonourScore != 2 ||
		hidden.Account.CreatedAt != 0 || hidden.Stats.Matches != 0 || hidden.Stats.Rating.Score != 0 {
		t.Fatalf("private API leaderboard row: %+v", hidden)
	}

	resp = get(t, guest, ts.URL+"/leaderboard/expanded")
	expanded := body(t, resp)
	rowAt = strings.Index(expanded, `href="/player/Cedar"`)
	if rowAt < 0 {
		t.Fatal("private Cedar row missing from expanded leaderboard")
	}
	rowStart = strings.LastIndex(expanded[:rowAt], "<tr")
	rowEnd = strings.Index(expanded[rowAt:], "</tr>")
	if rowStart < 0 || rowEnd < 0 {
		t.Fatal("private Cedar row missing from expanded leaderboard")
	}
	row = expanded[rowStart : rowAt+rowEnd]
	if !strings.Contains(row, ">1200</td>") || !strings.Contains(row, ">2</td>") || !strings.Contains(row, "privacy-lock") {
		t.Errorf("expanded private row did not preserve only MMR and Honour: %s", row)
	}
}

type leaderboardAPIBody struct {
	Players []struct {
		Account store.Account `json:"account"`
		Stats   store.Stats   `json:"stats"`
	} `json:"players"`
	Sort string `json:"sort"`
}

func apiPlayerNames(board leaderboardAPIBody) []string {
	names := make([]string, len(board.Players))
	for i, p := range board.Players {
		names[i] = p.Account.Username
	}
	return names
}

func fetchLeaderboardAPI(t *testing.T, client *http.Client, url string) (leaderboardAPIBody, string) {
	t.Helper()
	resp := get(t, client, url)
	text := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("%s: status %d: %s", url, resp.StatusCode, text)
	}
	var out leaderboardAPIBody
	if err := json.Unmarshal([]byte(text), &out); err != nil {
		t.Fatalf("%s: JSON: %v: %s", url, err, text)
	}
	return out, text
}

func wantAPILeaderboard(t *testing.T, label string, board leaderboardAPIBody, wantSort string, wantOrder ...string) {
	t.Helper()
	if board.Sort != wantSort {
		t.Errorf("%s: sort = %q, want %q", label, board.Sort, wantSort)
	}
	if got := strings.Join(apiPlayerNames(board), ","); got != strings.Join(wantOrder, ",") {
		t.Errorf("%s: players = %v, want %v", label, apiPlayerNames(board), wantOrder)
	}
}

func TestLeaderboardAPISortLimitAndCompatibility(t *testing.T) {
	ts, _, st := newTestServer(t)
	client := ts.Client()
	seedWebLeaderboard(t, st)
	mmrOrder := []string{"Ghost", "Bravo", "Cedar", "Ace"}
	scoreOrder := []string{"Ace", "Cedar", "Bravo", "Ghost"}
	honourOrder := []string{"Cedar", "Bravo", "Ghost", "Ace"}

	// Default request keeps the old shape: account+stats players in MMR order, plus sort.
	board, text := fetchLeaderboardAPI(t, client, ts.URL+"/api/leaderboard")
	wantAPILeaderboard(t, "default", board, "mmr", mmrOrder...)
	for _, want := range []string{`"players":[{`, `"account":{`, `"stats":{`, `"rating":{`, `"sort":"mmr"`} {
		if !strings.Contains(text, want) {
			t.Errorf("default API response missing %q: %s", want, text)
		}
	}

	scoreBoard, _ := fetchLeaderboardAPI(t, client, ts.URL+"/api/leaderboard?sort=score")
	wantAPILeaderboard(t, "score", scoreBoard, "score", scoreOrder...)
	if !(scoreBoard.Players[0].Stats.Rating.Score > scoreBoard.Players[1].Stats.Rating.Score) {
		t.Errorf("score API order not descending by score: %+v %+v", scoreBoard.Players[0].Stats.Rating, scoreBoard.Players[1].Stats.Rating)
	}
	if last := scoreBoard.Players[len(scoreBoard.Players)-1]; last.Account.Username != "Ghost" || last.Stats.Rating.Rounds != 0 {
		t.Errorf("score API should list the uncounted player last: %s rounds=%d", last.Account.Username, last.Stats.Rating.Rounds)
	}

	honourBoard, _ := fetchLeaderboardAPI(t, client, ts.URL+"/api/leaderboard?sort=honour")
	wantAPILeaderboard(t, "honour", honourBoard, "honour", honourOrder...)
	if honourBoard.Players[0].Account.HonourScore != 2 || honourBoard.Players[len(honourBoard.Players)-1].Account.HonourScore != -2 {
		t.Errorf("honour API scores: first=%d last=%d, want 2 and -2",
			honourBoard.Players[0].Account.HonourScore, honourBoard.Players[len(honourBoard.Players)-1].Account.HonourScore)
	}

	upperHonour, _ := fetchLeaderboardAPI(t, client, ts.URL+"/api/leaderboard?sort=HONOUR")
	wantAPILeaderboard(t, "uppercase honour", upperHonour, "honour", honourOrder...)
	unknown, _ := fetchLeaderboardAPI(t, client, ts.URL+"/api/leaderboard?sort=retired")
	wantAPILeaderboard(t, "unknown sort", unknown, "mmr", mmrOrder...)

	// ?limit= truncates, defaults to 50 for missing/invalid/non-positive values and is
	// clamped to 200 (the cap itself is covered by the store test).
	limited, _ := fetchLeaderboardAPI(t, client, ts.URL+"/api/leaderboard?limit=2")
	wantAPILeaderboard(t, "limit 2", limited, "mmr", "Ghost", "Bravo")
	limitedScore, _ := fetchLeaderboardAPI(t, client, ts.URL+"/api/leaderboard?sort=score&limit=2")
	wantAPILeaderboard(t, "score limit 2", limitedScore, "score", "Ace", "Cedar")
	for _, query := range []string{"?limit=0", "?limit=-5", "?limit=abc", "?limit=999"} {
		all, _ := fetchLeaderboardAPI(t, client, ts.URL+"/api/leaderboard"+query)
		wantAPILeaderboard(t, "default limit "+query, all, "mmr", mmrOrder...)
	}
}

func TestLeaderboardAPIEmptyBackwardCompatible(t *testing.T) {
	ts, _, _ := newTestServer(t)
	client := ts.Client()
	resp := get(t, client, ts.URL+"/api/leaderboard")
	text := body(t, resp)
	if resp.StatusCode != http.StatusOK || !strings.Contains(text, `"players":[]`) || !strings.Contains(text, `"sort":"mmr"`) {
		t.Fatalf("empty /api/leaderboard: %d %s", resp.StatusCode, text)
	}
	resp = get(t, client, ts.URL+"/leaderboard?sort=score")
	page := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("empty /leaderboard?sort=score: %d", resp.StatusCode)
	}
	if !strings.Contains(page, "No rated gathers yet.") {
		t.Error("empty leaderboard is missing its empty state")
	}
	assertActiveSort(t, page, "score")
}

// seedSSMWeb writes one Super Soldat Mates rating row for an account.
func seedSSMWeb(t *testing.T, st *store.Store, accountID int64, mmr int) {
	t.Helper()
	if _, err := st.DB().Exec(`INSERT OR REPLACE INTO ssm_ratings (
		account_id, mmr, mu, sigma, games, wins, losses,
		kills, deaths, damage_dealt, damage_taken, headshots, shots_fired, shots_hit, updated_at)
		VALUES (?, ?, 25.0, 8.333333333333334, 3, 2, 1, 12, 5, 900, 400, 2, 40, 15, 1800000010)`,
		accountID, mmr); err != nil {
		t.Fatalf("seed SSM: %v", err)
	}
}

func TestLeaderboardTabsRoutesAndActiveBoard(t *testing.T) {
	ts, _, st := newTestServer(t)
	client := ts.Client()
	seedWebLeaderboard(t, st)

	// Seed distinct names on each board so a tab showing another board's data is caught.
	dmAlice := registerAccount(t, ts, "DmAlice", "correct horse battery")
	dmBob := registerAccount(t, ts, "DmBob", "correct horse battery")
	seedDeathmatch(t, st, dmAlice.Account.ID, dmBob.Account.ID)

	ssmStar := registerAccount(t, ts, "SsmStar", "correct horse battery")
	seedSSMWeb(t, st, ssmStar.Account.ID, 1300)

	runStar := registerAccount(t, ts, "RunStar", "correct horse battery")
	ropeStar := registerAccount(t, ts, "RopeStar", "correct horse battery")
	if _, err := st.DB().Exec(`INSERT INTO run_routes(mode, map_name, revision, active, registered_at)
		VALUES ('run', 'ctf_Guardian', 1, 1, 1800000000), ('rope', 'ctf_Guardian', 1, 1, 1800000000)`); err != nil {
		t.Fatal(err)
	}
	if _, err := st.DB().Exec(`INSERT INTO run_bests(mode, map_name, revision, account_id, ticks, achieved_at)
		VALUES ('run', 'ctf_Guardian', 1, ?, 1000, 100), ('rope', 'ctf_Guardian', 1, ?, 1000, 100)`,
		runStar.Account.ID, ropeStar.Account.ID); err != nil {
		t.Fatal(err)
	}

	tabs := []string{"ctf-gather", "dm", "run-mode", "rope-mode", "ssm"}
	checkTabs := func(t *testing.T, page, active string) {
		t.Helper()
		for _, tab := range tabs {
			want := `href="/leaderboard/` + tab + `"`
			if !strings.Contains(page, want) {
				t.Errorf("tab bar missing %q", want)
			}
			label := `>` + tab + `</a>`
			if !strings.Contains(page, label) {
				t.Errorf("tab bar missing label %q", label)
			}
			activeLink := `class="heat-btn is-active" href="/leaderboard/` + tab + `" aria-current="page">` + tab + `</a>`
			if tab == active {
				if !strings.Contains(page, activeLink) {
					t.Errorf("tab %q is not marked active with the active class and aria-current", tab)
				}
			} else if strings.Contains(page, activeLink) {
				t.Errorf("tab %q is marked active while %q is selected", tab, active)
			}
		}
	}
	// The tab bar must sit above the board section on every view.
	checkTabAtTop := func(t *testing.T, page, active, boardMarker string) {
		t.Helper()
		tabAt := strings.Index(page, `class="leaderboard-tabs`)
		boardAt := strings.Index(page, boardMarker)
		if tabAt < 0 || boardAt < 0 || tabAt > boardAt {
			t.Errorf("tab bar (%d) is not above the %s board (%d)", tabAt, active, boardAt)
		}
	}

	// Default /leaderboard is the ctf-gather tab and loads only the gather board.
	for _, path := range []string{"/leaderboard", "/leaderboard/ctf-gather"} {
		resp := get(t, client, ts.URL+path)
		page := body(t, resp)
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("%s: %d", path, resp.StatusCode)
		}
		checkTabs(t, page, "ctf-gather")
		checkTabAtTop(t, page, "ctf-gather", `id="gather"`)
		for _, want := range []string{`id="gather"`, "<h2>Gather</h2>", "/player/Ace"} {
			if !strings.Contains(page, want) {
				t.Errorf("%s: gather tab missing %q", path, want)
			}
		}
		for _, gone := range []string{`id="deathmatch"`, `id="super-soldat-mates"`, `id="global"`, "DmAlice", "SsmStar", "RunStar", "RopeStar"} {
			if strings.Contains(page, gone) {
				t.Errorf("%s: gather tab also rendered %q", path, gone)
			}
		}
	}

	// dm shows only the deathmatch board.
	resp := get(t, client, ts.URL+"/leaderboard/dm")
	page := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/leaderboard/dm: %d", resp.StatusCode)
	}
	checkTabs(t, page, "dm")
	checkTabAtTop(t, page, "dm", `id="deathmatch"`)
	if !strings.Contains(page, `id="deathmatch"`) || !strings.Contains(page, "DmAlice") || !strings.Contains(page, "DmBob") {
		t.Error("/leaderboard/dm missing the deathmatch board")
	}
	for _, gone := range []string{`id="gather"`, `id="super-soldat-mates"`, `id="global"`, "/player/Ace", "SsmStar", "RunStar"} {
		if strings.Contains(page, gone) {
			t.Errorf("/leaderboard/dm also rendered %q", gone)
		}
	}

	// ssm shows only the Super Soldat Mates board.
	resp = get(t, client, ts.URL+"/leaderboard/ssm")
	page = body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/leaderboard/ssm: %d", resp.StatusCode)
	}
	checkTabs(t, page, "ssm")
	checkTabAtTop(t, page, "ssm", `id="super-soldat-mates"`)
	if !strings.Contains(page, `id="super-soldat-mates"`) || !strings.Contains(page, "SsmStar") {
		t.Error("/leaderboard/ssm missing the Super Soldat Mates board")
	}
	for _, gone := range []string{`id="gather"`, `id="deathmatch"`, `id="global"`, "/player/Ace", "DmAlice", "RunStar"} {
		if strings.Contains(page, gone) {
			t.Errorf("/leaderboard/ssm also rendered %q", gone)
		}
	}

	// run-mode and rope-mode share the run page frame but each loads only its own mode.
	resp = get(t, client, ts.URL+"/leaderboard/run-mode")
	page = body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/leaderboard/run-mode: %d", resp.StatusCode)
	}
	checkTabs(t, page, "run-mode")
	checkTabAtTop(t, page, "run-mode", `id="global"`)
	for _, want := range []string{`id="global"`, "Global ranking", "Maps", "RunStar", `href="/leaderboard/run-mode?map=ctf_Guardian"`, "<h2>run-mode</h2>"} {
		if !strings.Contains(page, want) {
			t.Errorf("/leaderboard/run-mode missing %q", want)
		}
	}
	for _, gone := range []string{`id="gather"`, `id="deathmatch"`, `id="super-soldat-mates"`, "RopeStar", ">Run<", "Rope Run"} {
		if strings.Contains(page, gone) {
			t.Errorf("/leaderboard/run-mode also rendered %q", gone)
		}
	}

	resp = get(t, client, ts.URL+"/leaderboard/rope-mode")
	page = body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/leaderboard/rope-mode: %d", resp.StatusCode)
	}
	checkTabs(t, page, "rope-mode")
	checkTabAtTop(t, page, "rope-mode", `id="global"`)
	for _, want := range []string{`id="global"`, "Global ranking", "Maps", "RopeStar", `href="/leaderboard/rope-mode?map=ctf_Guardian"`, "<h2>rope-mode</h2>"} {
		if !strings.Contains(page, want) {
			t.Errorf("/leaderboard/rope-mode missing %q", want)
		}
	}
	for _, gone := range []string{`id="gather"`, `id="deathmatch"`, `id="super-soldat-mates"`, "RunStar", ">Rope Run<", "Run/Rope Run"} {
		if strings.Contains(page, gone) {
			t.Errorf("/leaderboard/rope-mode also rendered %q", gone)
		}
	}

	// The old run URLs redirect to the clean tab URLs and keep ?map=.
	for old, newPath := range map[string]string{
		"/leaderboard/run":  "/leaderboard/run-mode",
		"/leaderboard/rope": "/leaderboard/rope-mode",
	} {
		resp := get(t, client, ts.URL+old+"?map=ctf_Guardian")
		body(t, resp)
		if resp.StatusCode != http.StatusOK {
			t.Errorf("%s redirect: %d", old, resp.StatusCode)
		}
		if resp.Request == nil || resp.Request.URL.Path != newPath {
			t.Errorf("%s redirected to %v, want %s", old, resp.Request.URL, newPath)
		}
		if got := resp.Request.URL.Query().Get("map"); got != "ctf_Guardian" {
			t.Errorf("%s redirect dropped the map query: got %q", old, got)
		}
	}

	// The old /ssm and /super-soldat-mates URLs land on the ssm tab.
	for _, old := range []string{"/ssm", "/super-soldat-mates"} {
		resp := get(t, client, ts.URL+old)
		body(t, resp)
		if resp.StatusCode != http.StatusOK {
			t.Errorf("%s redirect: %d", old, resp.StatusCode)
		}
		if resp.Request == nil || resp.Request.URL.Path != "/leaderboard/ssm" {
			t.Errorf("%s redirected to %v, want /leaderboard/ssm", old, resp.Request.URL)
		}
	}

	// The tab bar is present with all five labels on the default view even before any
	// board has data.
	freshTS, _, _ := newTestServer(t)
	resp = get(t, freshTS.Client(), freshTS.URL+"/leaderboard")
	emptyPage := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("empty default leaderboard: %d", resp.StatusCode)
	}
	checkTabs(t, emptyPage, "ctf-gather")
	if !strings.Contains(emptyPage, "No rated gathers yet.") {
		t.Error("empty default leaderboard is missing the gather empty state")
	}
	if strings.Contains(emptyPage, "No deathmatch rounds yet.") || strings.Contains(emptyPage, "No Super Soldat Mates matches yet.") {
		t.Error("empty default leaderboard rendered another board's empty state")
	}
}
