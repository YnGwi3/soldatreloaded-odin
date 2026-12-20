package web

import (
	"context"
	"net/http"
	"strings"
	"testing"

	"soldatreloaded/platform/internal/store"
)

// seedClanStatsFixture builds the same scenario the store tests use: seven players, three
// clans, two completed gathers, a completed draw, an aborted gather and a live gather full
// of huge stats that must never be counted.
func seedClanStatsFixture(t *testing.T, st *store.Store) {
	t.Helper()
	ctx := context.Background()
	now := int64(1_800_000_000)
	mk := func(name, faction string, mmr int) store.Account {
		t.Helper()
		a, err := st.CreateAccount(ctx, name, "hash", now)
		if err != nil {
			t.Fatal(err)
		}
		if err := st.SaveProfile(ctx, a.ID, faction, "", "", now); err != nil {
			t.Fatalf("profile %s: %v", name, err)
		}
		if _, err := st.DB().ExecContext(ctx, `UPDATE accounts SET mmr = ? WHERE id = ?`, mmr, a.ID); err != nil {
			t.Fatal(err)
		}
		return a
	}
	alice := mk("Alice", store.FactionCommunists, 1200)
	bob := mk("Bob", store.FactionCommunists, 1000)
	eve := mk("Eve", store.FactionCommunists, 1400)
	carol := mk("Carol", store.FactionFascists, 1100)
	frank := mk("Frank", store.FactionFascists, 1000)
	dave := mk("Dave", store.FactionNone, 1000)
	gina := mk("Gina", store.FactionCommunists, 1000)
	if _, err := st.CreateClan(ctx, alice.ID, "Red Star", "RS", now); err != nil {
		t.Fatal(err)
	}
	if _, err := st.JoinClan(ctx, bob.ID, "RS", now); err != nil {
		t.Fatal(err)
	}
	if _, err := st.CreateClan(ctx, carol.ID, "Axis", "AX", now); err != nil {
		t.Fatal(err)
	}
	if _, err := st.JoinClan(ctx, frank.ID, "AX", now); err != nil {
		t.Fatal(err)
	}
	if _, err := st.CreateClan(ctx, eve.ID, "Lone", "LONE", now); err != nil {
		t.Fatal(err)
	}

	type participant struct {
		acc  store.Account
		team string
	}
	exec := func(sql string, args ...any) {
		t.Helper()
		if _, err := st.DB().ExecContext(ctx, sql, args...); err != nil {
			t.Fatalf("%s: %v", sql, err)
		}
	}
	addMatch := func(id int64, status string, winner, ended any, players []participant) {
		t.Helper()
		exec(`INSERT INTO matches (id, started_at, ended_at, status, winner_team) VALUES (?, ?, ?, ?, ?)`,
			id, now+int64(id)*10000, ended, status, winner)
		for _, p := range players {
			exec(`INSERT INTO match_players (match_id, account_id, username, team, captain, mmr_before) VALUES (?, ?, ?, ?, 0, ?)`,
				id, p.acc.ID, p.acc.Username, p.team, 1000)
		}
	}
	addMap := func(matchID int64, mapNumber int, mapName string) {
		t.Helper()
		exec(`INSERT INTO match_maps (match_id, map_number, map_name, pick_team, pick_kind, winner_team, alpha_caps, bravo_caps, duration_seconds, ended_at)
			VALUES (?, ?, ?, 'alpha', 'pick', NULL, 0, 0, 600, ?)`, matchID, mapNumber, mapName, now+matchID*10000+int64(mapNumber)*100)
	}
	addStats := func(matchID int64, mapNumber int, acc store.Account, team string, kills, deaths, captures int) {
		t.Helper()
		exec(`INSERT INTO player_map_stats (match_id, map_number, account_id, team, kills, deaths, captures) VALUES (?, ?, ?, ?, ?, ?, ?)`,
			matchID, mapNumber, acc.ID, team, kills, deaths, captures)
	}

	// Match 1: completed, Alpha wins. Alpha: Alice, Carol, Eve; Bravo: Bob, Dave, Frank.
	addMatch(1, "completed", "alpha", now+1800, []participant{
		{alice, "alpha"}, {carol, "alpha"}, {eve, "alpha"},
		{bob, "bravo"}, {dave, "bravo"}, {frank, "bravo"},
	})
	addMap(1, 1, "ctf_Guardian")
	addStats(1, 1, alice, "alpha", 10, 3, 2)
	addStats(1, 1, carol, "alpha", 7, 5, 1)
	addStats(1, 1, eve, "alpha", 4, 4, 0)
	addStats(1, 1, bob, "bravo", 5, 8, 0)
	addStats(1, 1, dave, "bravo", 3, 6, 1)
	addStats(1, 1, frank, "bravo", 2, 9, 0)

	// Match 2: completed, Bravo wins, two maps. Alpha: Bob, Carol, Eve; Bravo: Alice, Frank, Dave.
	addMatch(2, "completed", "bravo", now+3800, []participant{
		{bob, "alpha"}, {carol, "alpha"}, {eve, "alpha"},
		{alice, "bravo"}, {frank, "bravo"}, {dave, "bravo"},
	})
	addMap(2, 1, "ctf_Blade")
	addMap(2, 2, "ctf_Flash")
	addStats(2, 1, alice, "bravo", 6, 2, 1)
	addStats(2, 2, alice, "bravo", 4, 1, 2)
	addStats(2, 1, bob, "alpha", 4, 5, 0)
	addStats(2, 2, bob, "alpha", 2, 4, 0)
	addStats(2, 1, carol, "alpha", 3, 4, 0)
	addStats(2, 2, carol, "alpha", 2, 3, 1)
	addStats(2, 1, eve, "alpha", 2, 3, 0)
	addStats(2, 2, eve, "alpha", 1, 2, 0)
	addStats(2, 1, frank, "bravo", 5, 1, 0)
	addStats(2, 2, frank, "bravo", 3, 2, 0)
	addStats(2, 1, dave, "bravo", 1, 2, 0)
	addStats(2, 2, dave, "bravo", 0, 1, 0)

	// Match 3: completed draw. Alpha: Alice, Bob, Gina; Bravo: Carol, Frank, Dave.
	addMatch(3, "completed", "draw", now+5800, []participant{
		{alice, "alpha"}, {bob, "alpha"}, {gina, "alpha"},
		{carol, "bravo"}, {frank, "bravo"}, {dave, "bravo"},
	})
	addMap(3, 1, "ctf_Spark")
	addStats(3, 1, alice, "alpha", 2, 2, 0)
	addStats(3, 1, bob, "alpha", 1, 1, 0)
	addStats(3, 1, gina, "alpha", 3, 3, 0)
	addStats(3, 1, carol, "bravo", 2, 2, 0)
	addStats(3, 1, frank, "bravo", 1, 1, 0)
	addStats(3, 1, dave, "bravo", 1, 1, 0)

	// Match 4: aborted, huge stats; must never count.
	addMatch(4, "aborted", nil, now+7000, []participant{
		{alice, "alpha"}, {bob, "alpha"}, {carol, "alpha"},
		{eve, "bravo"}, {frank, "bravo"}, {dave, "bravo"},
	})
	addMap(4, 1, "ctf_Guardian")
	for _, p := range []participant{
		{alice, "alpha"}, {bob, "alpha"}, {carol, "alpha"},
		{eve, "bravo"}, {frank, "bravo"}, {dave, "bravo"},
	} {
		addStats(4, 1, p.acc, p.team, 99, 0, 9)
	}

	// Match 5: live, also with huge stats; must never count either.
	addMatch(5, "live", nil, nil, []participant{
		{alice, "alpha"}, {carol, "alpha"}, {bob, "bravo"}, {frank, "bravo"},
	})
	addMap(5, 1, "ctf_Blade")
	for _, p := range []participant{
		{alice, "alpha"}, {carol, "alpha"}, {bob, "bravo"}, {frank, "bravo"},
	} {
		addStats(5, 1, p.acc, p.team, 50, 0, 5)
	}
}

func TestClanAndFactionPages(t *testing.T) {
	ts, _, st := newTestServer(t)
	base := ts.URL
	seedClanStatsFixture(t, st)
	guest := ts.Client()

	// --- /clans: every clan with aggregates, linked to its detail page ---
	resp := get(t, guest, base+"/clans")
	page := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/clans: %d", resp.StatusCode)
	}
	if strings.Contains(page, "{{") || strings.Contains(page, "%!") {
		t.Error("/clans template output looks unfinished")
	}
	for _, want := range []string{
		"<title>Clans &amp; factions — Soldat Reloaded</title>",
		"<h1>Clans &amp; factions</h1>",
		`<a href="/clans" aria-current="page">Clans &amp; factions</a>`,
		`href="/clans/AX"`, `href="/clans/LONE"`, `href="/clans/RS"`,
		"Axis", "Lone", "Red Star", "Communists", "Fascists",
		"Members", "Avg MMR", "Gathers", "W–L", "Kills", "Deaths", "K/D", "Captures",
		">1050.0<", ">1400.0<", ">1100.0<",
		">2–2<", ">1–1<", ">25<", ">27<", ">34<", ">26<",
		">0.93<", ">0.78<", ">1.31<", ">5<",
		"Only completed gathers count", "current members", "draw", "Avg MMR",
	} {
		if !strings.Contains(page, want) {
			t.Errorf("/clans missing %q", want)
		}
	}
	// Ordered by name: Axis, Lone, Red Star.
	axAt, loneAt, rsAt := strings.Index(page, `href="/clans/AX"`), strings.Index(page, `href="/clans/LONE"`), strings.Index(page, `href="/clans/RS"`)
	if axAt < 0 || loneAt < 0 || rsAt < 0 || !(axAt < loneAt && loneAt < rsAt) {
		t.Errorf("/clans order: AX=%d LONE=%d RS=%d", axAt, loneAt, rsAt)
	}
	// Aborted and live stats (99 and 50 kills) were not counted.
	if strings.Contains(page, ">99<") || strings.Contains(page, ">171<") {
		t.Error("/clans counted aborted or live match stats")
	}

	// --- /clans/{tag}: case-insensitive lookup, aggregate stats, roster with records ---
	resp = get(t, guest, base+"/clans/rs")
	rsPage := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/clans/rs: %d", resp.StatusCode)
	}
	if strings.Contains(rsPage, "{{") || strings.Contains(rsPage, "%!") {
		t.Error("/clans/rs template output looks unfinished")
	}
	for _, want := range []string{
		"<title>[RS] Red Star — Soldat Reloaded</title>",
		"<h1>[RS] Red Star</h1>",
		`<a href="/clans" aria-current="page">Clans &amp; factions</a>`,
		"Communists", "2 current members",
		`href="/player/Alice"`, `href="/player/Bob"`,
		"Owner", "Member",
		">1200<", ">1000<", ">2.75<", ">0.67<", ">1.31<",
		">22<", ">8<", ">12<", ">18<",
		"Only completed gathers count", "owner is listed first", "draw",
	} {
		if !strings.Contains(rsPage, want) {
			t.Errorf("/clans/rs missing %q", want)
		}
	}
	if strings.Index(rsPage, `href="/player/Alice"`) > strings.Index(rsPage, `href="/player/Bob"`) {
		t.Error("/clans/rs roster is not owner-first")
	}
	resp = get(t, guest, base+"/clans/RS")
	body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Errorf("/clans/RS (upper case): %d", resp.StatusCode)
	}
	resp = get(t, guest, base+"/clans/LONE")
	lonePage := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/clans/LONE: %d", resp.StatusCode)
	}
	for _, want := range []string{"<h1>[LONE] Lone</h1>", "Eve", "1 current member", ">1400.0<", ">0.78<"} {
		if !strings.Contains(lonePage, want) {
			t.Errorf("/clans/LONE missing %q", want)
		}
	}
	resp = get(t, guest, base+"/clans/NOPE")
	missing := body(t, resp)
	if resp.StatusCode != http.StatusNotFound || !strings.Contains(missing, "No clan with that tag exists.") {
		t.Errorf("/clans/NOPE: %d, missing the not-found message", resp.StatusCode)
	}

	// --- /factions: both factions, aggregates, clans and top members ---
	resp = get(t, guest, base+"/factions")
	factions := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/factions: %d", resp.StatusCode)
	}
	if strings.Contains(factions, "{{") || strings.Contains(factions, "%!") {
		t.Error("/factions template output looks unfinished")
	}
	for _, want := range []string{
		"<title>Clans &amp; factions — Soldat Reloaded</title>",
		"<h1>Clans &amp; factions</h1>",
		`<a href="/clans" aria-current="page">Clans &amp; factions</a>`,
		"Communists", "Fascists",
		">4<", ">2<", ">1150.0<", ">1050.0<",
		">9<", ">6<", ">3–3<", ">2–2<",
		">44<", ">38<", ">25<", ">27<", ">1.16<", ">0.93<", ">5<",
		"Both factions are always shown", "current member", "draw", "clan count",
		"Clans (2)", "Clans (1)", "Top members by MMR",
		`href="/clans/LONE"`, `href="/clans/RS"`, `href="/clans/AX"`,
		`href="/player/Eve"`, `href="/player/Alice"`, `href="/player/Bob"`, `href="/player/Gina"`,
		`href="/player/Carol"`, `href="/player/Frank"`,
	} {
		if !strings.Contains(factions, want) {
			t.Errorf("/factions missing %q", want)
		}
	}
	// Communists come first; top members are ordered by MMR with ties by username.
	factionsStart := strings.Index(factions, `id="factions"`)
	if factionsStart < 0 {
		t.Fatal("/clans has no factions section")
	}
	factionsOnly := factions[factionsStart:]
	if strings.Index(factionsOnly, "faction-communists") > strings.Index(factionsOnly, "faction-fascists") {
		t.Error("/clans factions section lists Fascists before Communists")
	}
	eveAt := strings.Index(factions, `href="/player/Eve"`)
	aliceAt := strings.Index(factions, `href="/player/Alice"`)
	bobAt := strings.Index(factions, `href="/player/Bob"`)
	ginaAt := strings.Index(factions, `href="/player/Gina"`)
	carolAt := strings.Index(factions, `href="/player/Carol"`)
	frankAt := strings.Index(factions, `href="/player/Frank"`)
	if eveAt < 0 || aliceAt < 0 || bobAt < 0 || ginaAt < 0 || carolAt < 0 || frankAt < 0 ||
		!(eveAt < aliceAt && aliceAt < bobAt && bobAt < ginaAt) || !(carolAt < frankAt) {
		t.Errorf("/factions top-member order: Eve=%d Alice=%d Bob=%d Gina=%d Carol=%d Frank=%d", eveAt, aliceAt, bobAt, ginaAt, carolAt, frankAt)
	}
	// Dave has no faction, so he appears in neither faction's lists.
	if strings.Contains(factions, "Dave") {
		t.Error("/factions lists factionless Dave")
	}

	// --- Empty states on a fresh database ---
	emptyTS, _, _ := newTestServer(t)
	resp = get(t, emptyTS.Client(), emptyTS.URL+"/clans")
	emptyClans := body(t, resp)
	if resp.StatusCode != http.StatusOK || !strings.Contains(emptyClans, "No clans yet.") || !strings.Contains(emptyClans, `href="/social"`) {
		t.Errorf("empty /clans: %d", resp.StatusCode)
	}
	resp = get(t, emptyTS.Client(), emptyTS.URL+"/factions")
	emptyFactions := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("empty /factions: %d", resp.StatusCode)
	}
	for _, want := range []string{
		"Communists", "Fascists", ">0.0<",
		"No clans for this faction yet.", "No members have joined this faction yet.",
	} {
		if !strings.Contains(emptyFactions, want) {
			t.Errorf("empty /factions missing %q", want)
		}
	}
	resp = get(t, emptyTS.Client(), emptyTS.URL+"/clans/NOPE")
	body(t, resp)
	if resp.StatusCode != http.StatusNotFound {
		t.Errorf("empty /clans/NOPE: %d, want 404", resp.StatusCode)
	}

	// --- Nav and links ---
	resp = get(t, guest, base+"/")
	home := body(t, resp)
	if got := strings.Count(home, `href="/clans"`); got != 2 {
		t.Errorf("home page has %d Clans links, want header and footer", got)
	}
	if strings.Contains(home, `href="/factions"`) {
		t.Error("home page still links to the removed Factions tab")
	}
	lbAt := strings.Index(home, `href="/leaderboard"`)
	clansAt := strings.Index(home, `href="/clans"`)
	socialAt := strings.Index(home, `href="/social"`)
	if !(lbAt >= 0 && lbAt < clansAt && clansAt < socialAt) {
		t.Errorf("nav order: leaderboard=%d clans=%d social=%d", lbAt, clansAt, socialAt)
	}
	// The leaderboard and social pages link to the public stats pages too.
	resp = get(t, guest, base+"/leaderboard")
	lbPage := body(t, resp)
	for _, want := range []string{`href="/clans"`, "<h1>Leaderboards</h1>"} {
		if !strings.Contains(lbPage, want) {
			t.Errorf("/leaderboard missing %q", want)
		}
	}
	// The authenticated Social page links to the stats pages, and the clan's own page once
	// the viewer is in one.
	webClient, _ := webRegister(t, ts, "WebUser")
	resp = get(t, webClient, base+"/social")
	socialPage := body(t, resp)
	if resp.StatusCode != http.StatusOK || !strings.Contains(socialPage, `href="/clans"`) || !strings.Contains(socialPage, `href="/clans#factions"`) {
		t.Errorf("social page links to Clans/Factions: %d", resp.StatusCode)
	}

	// --- Existing JSON endpoints stay compatible ---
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
	resp = get(t, webClient, base+"/api/social")
	socialAPI := body(t, resp)
	if resp.StatusCode != http.StatusOK || !strings.Contains(socialAPI, `"profile":{`) ||
		!strings.Contains(socialAPI, `"friends":[]`) || !strings.Contains(socialAPI, `"clan":null`) {
		t.Errorf("/api/social: %d %s", resp.StatusCode, socialAPI)
	}
}
