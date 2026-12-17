package store

import (
	"context"
	"errors"
	"testing"
)

func TestClanAndFactionStatsAggregates(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	now := int64(1_800_000_000)
	mk := func(name, faction string, mmr int) Account {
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
	alice := mk("Alice", FactionCommunists, 1200)
	bob := mk("Bob", FactionCommunists, 1000)
	eve := mk("Eve", FactionCommunists, 1400)
	carol := mk("Carol", FactionFascists, 1100)
	frank := mk("Frank", FactionFascists, 1000)
	dave := mk("Dave", FactionNone, 1000)
	gina := mk("Gina", FactionCommunists, 1000)

	red, err := st.CreateClan(ctx, alice.ID, "Red Star", "RS", now)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := st.JoinClan(ctx, bob.ID, "RS", now); err != nil {
		t.Fatal(err)
	}
	axis, err := st.CreateClan(ctx, carol.ID, "Axis", "AX", now)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := st.JoinClan(ctx, frank.ID, "AX", now); err != nil {
		t.Fatal(err)
	}
	lone, err := st.CreateClan(ctx, eve.ID, "Lone", "LONE", now)
	if err != nil {
		t.Fatal(err)
	}

	type participant struct {
		acc  Account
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
	addStats := func(matchID int64, mapNumber int, acc Account, team string, kills, deaths, captures int) {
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
	// A draw is a gather appearance but neither a win nor a loss.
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

	// Match 4: aborted with players, map and huge stats; nothing here may be counted.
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

	// Match 5: still live, also with stats; nothing here may be counted either.
	addMatch(5, "live", nil, nil, []participant{
		{alice, "alpha"}, {carol, "alpha"}, {bob, "bravo"}, {frank, "bravo"},
	})
	addMap(5, 1, "ctf_Blade")
	for _, p := range []participant{
		{alice, "alpha"}, {carol, "alpha"}, {bob, "bravo"}, {frank, "bravo"},
	} {
		addStats(5, 1, p.acc, p.team, 50, 0, 5)
	}

	// --- All clans, ordered by name, with aggregates over current members ---
	clans, err := st.ClanStats(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if len(clans) != 3 {
		t.Fatalf("clan count: %d %+v", len(clans), clans)
	}
	if clans[0].Tag != "AX" || clans[1].Tag != "LONE" || clans[2].Tag != "RS" {
		t.Fatalf("clan order: %s, %s, %s", clans[0].Tag, clans[1].Tag, clans[2].Tag)
	}
	checkClan := func(where string, got ClanStats, id int64, tag, name, faction string, members int, avg float64,
		gathers, wins, losses, kills, deaths int, kd float64, captures int) {
		t.Helper()
		if got.ID != id || got.Tag != tag || got.Name != name || got.Faction != faction ||
			got.MemberCount != members || got.AverageMMR != avg ||
			got.Gathers != gathers || got.Wins != wins || got.Losses != losses ||
			got.Kills != kills || got.Deaths != deaths || got.KDRatio != kd || got.Captures != captures {
			t.Fatalf("%s: %+v", where, got)
		}
	}
	checkClan("Axis", clans[0], axis.ID, "AX", "Axis", FactionFascists, 2, 1050.0,
		6, 2, 2, 25, 27, 25.0/27.0, 2)
	checkClan("Lone", clans[1], lone.ID, "LONE", "Lone", FactionCommunists, 1, 1400.0,
		2, 1, 1, 7, 9, 7.0/9.0, 0)
	checkClan("Red Star", clans[2], red.ID, "RS", "Red Star", FactionCommunists, 2, 1100.0,
		6, 2, 2, 34, 26, 34.0/26.0, 5)
	for _, c := range clans {
		if len(c.Roster) != 0 {
			t.Fatalf("overview clan %s carries a roster: %+v", c.Tag, c.Roster)
		}
	}

	// --- One clan by tag (case-insensitive) with roster and member records ---
	rs, err := st.ClanStatsForTag(ctx, "rs")
	if err != nil {
		t.Fatal(err)
	}
	checkClan("Red Star detail", rs, red.ID, "RS", "Red Star", FactionCommunists, 2, 1100.0,
		6, 2, 2, 34, 26, 34.0/26.0, 5)
	if len(rs.Roster) != 2 {
		t.Fatalf("roster: %+v", rs.Roster)
	}
	// The owner comes first, then members by username.
	checkMember := func(where string, got MemberStats, username, role string, mmr, gathers, wins, losses, kills, deaths int, kd float64, captures int) {
		t.Helper()
		if got.Username != username || got.Role != role || got.MMR != mmr ||
			got.Gathers != gathers || got.Wins != wins || got.Losses != losses ||
			got.Kills != kills || got.Deaths != deaths || got.KDRatio != kd || got.Captures != captures {
			t.Fatalf("%s: %+v", where, got)
		}
	}
	checkMember("Alice roster", rs.Roster[0], "Alice", ClanRoleOwner, 1200, 3, 2, 0, 22, 8, 22.0/8.0, 5)
	checkMember("Bob roster", rs.Roster[1], "Bob", ClanRoleMember, 1000, 3, 0, 2, 12, 18, 12.0/18.0, 0)
	if rs.Roster[0].AccountID != alice.ID || rs.Roster[1].AccountID != bob.ID || rs.Roster[0].JoinedAt != now {
		t.Fatalf("roster ids/joined: %+v", rs.Roster)
	}
	loneDetail, err := st.ClanStatsForTag(ctx, "LONE")
	if err != nil {
		t.Fatal(err)
	}
	checkClan("Lone detail", loneDetail, lone.ID, "LONE", "Lone", FactionCommunists, 1, 1400.0,
		2, 1, 1, 7, 9, 7.0/9.0, 0)
	checkMember("Eve roster", loneDetail.Roster[0], "Eve", ClanRoleOwner, 1400, 2, 1, 1, 7, 9, 7.0/9.0, 0)
	if _, err := st.ClanStatsForTag(ctx, "NOPE"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("unknown clan tag: %v", err)
	}

	// --- Factions: both present, current members only, Dave (no faction) in neither ---
	factions, err := st.FactionStats(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if len(factions) != 2 || factions[0].Faction != FactionCommunists || factions[1].Faction != FactionFascists {
		t.Fatalf("faction order: %+v", factions)
	}
	comm, fasc := factions[0], factions[1]
	if comm.MemberCount != 4 || comm.ClanCount != 2 || comm.AverageMMR != 1150.0 ||
		comm.Gathers != 9 || comm.Wins != 3 || comm.Losses != 3 ||
		comm.Kills != 44 || comm.Deaths != 38 || comm.KDRatio != 44.0/38.0 || comm.Captures != 5 {
		t.Fatalf("communists: %+v", comm)
	}
	if fasc.MemberCount != 2 || fasc.ClanCount != 1 || fasc.AverageMMR != 1050.0 ||
		fasc.Gathers != 6 || fasc.Wins != 2 || fasc.Losses != 2 ||
		fasc.Kills != 25 || fasc.Deaths != 27 || fasc.KDRatio != 25.0/27.0 || fasc.Captures != 2 {
		t.Fatalf("fascists: %+v", fasc)
	}
	// Clans per faction are listed alphabetically with their stats.
	if len(comm.Clans) != 2 || comm.Clans[0].Tag != "LONE" || comm.Clans[1].Tag != "RS" {
		t.Fatalf("communist clans: %+v", comm.Clans)
	}
	if len(fasc.Clans) != 1 || fasc.Clans[0].Tag != "AX" {
		t.Fatalf("fascist clans: %+v", fasc.Clans)
	}
	// Top members: MMR descending, ties by username; at most five.
	wantCommTop := []string{"Eve", "Alice", "Bob", "Gina"}
	if len(comm.TopMembers) != len(wantCommTop) {
		t.Fatalf("communist top members: %+v", comm.TopMembers)
	}
	for i, want := range wantCommTop {
		if comm.TopMembers[i].Username != want {
			t.Fatalf("communist top member %d: got %q want %q", i, comm.TopMembers[i].Username, want)
		}
	}
	if comm.TopMembers[0].MMR != 1400 || comm.TopMembers[0].Gathers != 2 || comm.TopMembers[0].Kills != 7 {
		t.Fatalf("Eve top entry: %+v", comm.TopMembers[0])
	}
	if len(fasc.TopMembers) != 2 || fasc.TopMembers[0].Username != "Carol" || fasc.TopMembers[1].Username != "Frank" {
		t.Fatalf("fascist top members: %+v", fasc.TopMembers)
	}
	for _, f := range factions {
		for _, m := range f.TopMembers {
			if m.Username == "Dave" {
				t.Fatalf("factionless Dave listed in %s", f.Faction)
			}
		}
	}

	// --- Stats follow current members: leaving/moving moves the record ---
	if err := st.LeaveClan(ctx, bob.ID); err != nil {
		t.Fatal(err)
	}
	rs, err = st.ClanStatsForTag(ctx, "RS")
	if err != nil {
		t.Fatal(err)
	}
	checkClan("Red Star after Bob left", rs, red.ID, "RS", "Red Star", FactionCommunists, 1, 1200.0,
		3, 2, 0, 22, 8, 22.0/8.0, 5)
	if len(rs.Roster) != 1 || rs.Roster[0].Username != "Alice" {
		t.Fatalf("roster after Bob left: %+v", rs.Roster)
	}
	if err := st.SaveProfile(ctx, bob.ID, FactionFascists, "", "", now); err != nil {
		t.Fatal(err)
	}
	factions, err = st.FactionStats(ctx)
	if err != nil {
		t.Fatal(err)
	}
	comm, fasc = factions[0], factions[1]
	if comm.MemberCount != 3 || comm.ClanCount != 2 || comm.AverageMMR != 1200.0 ||
		comm.Gathers != 6 || comm.Wins != 3 || comm.Losses != 1 ||
		comm.Kills != 32 || comm.Deaths != 20 || comm.KDRatio != 32.0/20.0 || comm.Captures != 5 {
		t.Fatalf("communists after Bob moved: %+v", comm)
	}
	if fasc.MemberCount != 3 || fasc.ClanCount != 1 || fasc.AverageMMR != 3100.0/3.0 ||
		fasc.Gathers != 9 || fasc.Wins != 2 || fasc.Losses != 4 ||
		fasc.Kills != 37 || fasc.Deaths != 45 || fasc.KDRatio != 37.0/45.0 || fasc.Captures != 2 {
		t.Fatalf("fascists after Bob moved: %+v", fasc)
	}
	if len(fasc.TopMembers) != 3 || fasc.TopMembers[0].Username != "Carol" || fasc.TopMembers[1].Username != "Bob" || fasc.TopMembers[2].Username != "Frank" {
		t.Fatalf("fascist top members after move: %+v", fasc.TopMembers)
	}
}

func TestClanAndFactionStatsEmpty(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	clans, err := st.ClanStats(ctx)
	if err != nil || clans == nil || len(clans) != 0 {
		t.Fatalf("empty clans: %#v %v", clans, err)
	}
	factions, err := st.FactionStats(ctx)
	if err != nil || len(factions) != 2 {
		t.Fatalf("empty factions: %+v %v", factions, err)
	}
	wantOrder := []string{FactionCommunists, FactionFascists}
	for i, f := range factions {
		if f.Faction != wantOrder[i] || f.MemberCount != 0 || f.ClanCount != 0 || f.AverageMMR != 0 ||
			f.Gathers != 0 || f.Wins != 0 || f.Losses != 0 || f.Kills != 0 || f.Deaths != 0 ||
			f.KDRatio != 0 || f.Captures != 0 || len(f.Clans) != 0 || len(f.TopMembers) != 0 {
			t.Fatalf("empty faction %d: %+v", i, f)
		}
	}
	if _, err := st.ClanStatsForTag(ctx, "RS"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("unknown tag on empty store: %v", err)
	}
}
