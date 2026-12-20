package store

import (
	"context"
	"testing"
)

func TestWeaponAndMapStatsBreakdowns(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	now := int64(1_800_000_000)
	alice, err := st.CreateAccount(ctx, "Alice", "hash", now)
	if err != nil {
		t.Fatal(err)
	}
	bob, err := st.CreateAccount(ctx, "Bob", "hash", now)
	if err != nil {
		t.Fatal(err)
	}
	mustExec := func(sql string, args ...any) {
		t.Helper()
		if _, err := st.DB().ExecContext(ctx, sql, args...); err != nil {
			t.Fatalf("%s: %v", sql, err)
		}
	}
	mustExec(`INSERT INTO matches (id, started_at, ended_at, status, winner_team) VALUES (1, ?, ?, 'completed', 'alpha')`, now, now+600)
	mustExec(`INSERT INTO match_maps (match_id, map_number, map_name, winner_team, alpha_caps, bravo_caps, ended_at) VALUES (1, 1, 'ctf_Guardian', 'alpha', 10, 4, ?)`, now+600)
	mustExec(`INSERT INTO player_map_stats (match_id, map_number, account_id, team, kills, deaths, assists, damage_dealt, damage_taken, captures, headshots, shots_fired, shots_hit) VALUES (1, 1, ?, 'alpha', 10, 5, 2, 700, 300, 3, 4, 100, 50)`, alice.ID)
	mustExec(`INSERT INTO gather_weapon_stats (match_id, map_number, account_id, weapon, shots_fired, shots_hit, damage_dealt, kills, headshots) VALUES (1, 1, ?, 'AK-74', 80, 40, 500, 6, 3), (1, 1, ?, 'USSOCOM', 20, 10, 200, 4, 1)`, alice.ID, alice.ID)
	// An aborted gather must not count in either profile or overall totals.
	mustExec(`INSERT INTO matches (id, started_at, ended_at, status) VALUES (2, ?, ?, 'aborted')`, now, now+60)
	mustExec(`INSERT INTO match_maps (match_id, map_number, map_name, ended_at) VALUES (2, 1, 'ctf_Guardian', ?)`, now+60)
	mustExec(`INSERT INTO player_map_stats (match_id, map_number, account_id, team, kills) VALUES (2, 1, ?, 'alpha', 99)`, alice.ID)
	mustExec(`INSERT INTO gather_weapon_stats (match_id, map_number, account_id, weapon, kills) VALUES (2, 1, ?, 'AK-74', 99)`, alice.ID)

	mustExec(`INSERT INTO deathmatch_rounds (id, map_name, started_at, ended_at, duration_seconds, reason) VALUES (1, 'Arena', ?, ?, 300, 'time')`, now, now+300)
	mustExec(`INSERT INTO deathmatch_stats (round_id, account_id, username, kills, deaths, won, damage_dealt, damage_taken, headshots, shots_fired, shots_hit) VALUES (1, ?, 'Alice', 7, 3, 1, 600, 200, 2, 40, 20)`, alice.ID)
	mustExec(`INSERT INTO deathmatch_weapon_stats (round_id, account_id, weapon, shots_fired, shots_hit, damage_dealt, kills, headshots) VALUES (1, ?, 'AK-74', 30, 15, 450, 5, 2), (1, ?, 'Knife', 0, 0, 150, 2, 0)`, alice.ID, alice.ID)
	mustExec(`INSERT INTO deathmatch_rounds (id, map_name, started_at, ended_at, duration_seconds, reason) VALUES (2, 'Rok', ?, ?, 300, 'server')`, now, now+300)
	mustExec(`INSERT INTO deathmatch_stats (round_id, account_id, username, kills, deaths, won, damage_dealt, damage_taken, shots_fired, shots_hit) VALUES (2, ?, 'Bob', 2, 5, 0, 100, 400, 10, 5)`, bob.ID)

	profile, err := st.ProfileByUsername(ctx, "Alice")
	if err != nil {
		t.Fatal(err)
	}
	if len(profile.GatherMaps) != 1 || profile.GatherMaps[0].Map != "ctf_Guardian" || profile.GatherMaps[0].Plays != 1 ||
		profile.GatherMaps[0].Wins != 1 || profile.GatherMaps[0].Kills != 10 || profile.GatherMaps[0].Captures != 3 ||
		profile.GatherMaps[0].DamageDealt != 700 || profile.GatherMaps[0].KDRatio != 2 || profile.GatherMaps[0].Accuracy != 0.5 {
		t.Fatalf("gather maps: %+v", profile.GatherMaps)
	}
	if len(profile.GatherWeapons) != 2 || profile.GatherWeapons[0].Weapon != "AK-74" || profile.GatherWeapons[0].Kills != 6 ||
		profile.GatherWeapons[0].DamageDealt != 500 || profile.GatherWeapons[0].ShotsFired != 80 || profile.GatherWeapons[0].Accuracy != 0.5 ||
		profile.GatherWeapons[0].HeadshotRatio != 3.0/40.0 {
		t.Fatalf("gather weapons: %+v", profile.GatherWeapons)
	}
	if len(profile.DeathmatchMaps) != 1 || profile.DeathmatchMaps[0].Map != "Arena" || profile.DeathmatchMaps[0].Plays != 1 ||
		profile.DeathmatchMaps[0].Wins != 1 || profile.DeathmatchMaps[0].Kills != 7 || profile.DeathmatchMaps[0].Deaths != 3 ||
		profile.DeathmatchMaps[0].DamageDealt != 600 || profile.DeathmatchMaps[0].Accuracy != 0.5 {
		t.Fatalf("deathmatch maps: %+v", profile.DeathmatchMaps)
	}
	if len(profile.DeathmatchWeapons) != 2 || profile.DeathmatchWeapons[0].Weapon != "AK-74" || profile.DeathmatchWeapons[0].Kills != 5 ||
		profile.DeathmatchWeapons[0].DamageDealt != 450 {
		t.Fatalf("deathmatch weapons: %+v", profile.DeathmatchWeapons)
	}

	overall, err := st.OverallStats(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if len(overall.Gather.Maps) != 1 || overall.Gather.Maps[0].Map != "ctf_Guardian" || overall.Gather.Maps[0].Plays != 1 ||
		overall.Gather.Maps[0].Kills != 10 || overall.Gather.Weapons[0].Weapon != "AK-74" || overall.Gather.Weapons[0].Kills != 6 {
		t.Fatalf("overall gather: %+v", overall.Gather)
	}
	if len(overall.Deathmatch.Maps) != 2 || overall.Deathmatch.Maps[0].Map != "Arena" || overall.Deathmatch.Maps[0].Plays != 1 ||
		overall.Deathmatch.Maps[0].Kills != 7 || overall.Deathmatch.Maps[1].Map != "Rok" || overall.Deathmatch.Maps[1].Kills != 2 {
		t.Fatalf("overall deathmatch maps: %+v", overall.Deathmatch.Maps)
	}
	if len(overall.Deathmatch.Weapons) != 2 || overall.Deathmatch.Weapons[0].Weapon != "AK-74" || overall.Deathmatch.Weapons[0].Kills != 5 {
		t.Fatalf("overall deathmatch weapons: %+v", overall.Deathmatch.Weapons)
	}
}
