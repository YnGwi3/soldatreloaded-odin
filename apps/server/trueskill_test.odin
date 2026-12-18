package server

import "core:math"
import "core:os"
import "core:strings"
import "core:testing"

import "../../core/utils"

@(private = "file")
ts_team :: proc(mu: f64) -> [3]TrueSkill_Rating {
	return {TrueSkill_Rating{mu, TRUESKILL_SIGMA}, TrueSkill_Rating{mu, TRUESKILL_SIGMA}, TrueSkill_Rating{mu, TRUESKILL_SIGMA}}
}

// A gather uses TrueSkill: each player's own mean and uncertainty move, not one Elo
// delta for the whole team, and the displayed MMR follows the new mean.
@(test)
trueskill_equal_win_moves_players_and_uncertainty :: proc(t: ^testing.T) {
	alpha := ts_team(TRUESKILL_MU)
	bravo := ts_team(TRUESKILL_MU)
	before_mu := alpha[0].mu
	before_sigma := alpha[0].sigma
	testing.expect(t, trueskill_update(alpha[:], bravo[:], .Alpha))
	testing.expect(t, alpha[0].mu > before_mu, "the winner's mean rises")
	testing.expect(t, bravo[0].mu < before_mu, "the loser's mean falls")
	testing.expect(t, alpha[0].sigma < before_sigma, "a played match reduces uncertainty")
	testing.expect(t, trueskill_mmr(alpha[0].mu) > 1000, "the winner's displayed MMR rises")
	testing.expect(t, trueskill_mmr(bravo[0].mu) < 1000, "the loser's displayed MMR falls")
	testing.expect_value(t, trueskill_mmr(TRUESKILL_MU), i32(1000))
}

@(test)
trueskill_upset_moves_more_than_expected_win :: proc(t: ^testing.T) {
	low_a := ts_team(TRUESKILL_MU - 2.0)
	low_b := ts_team(TRUESKILL_MU + 2.0)
	testing.expect(t, trueskill_update(low_a[:], low_b[:], .Alpha))
	upset := low_a[0].mu - (TRUESKILL_MU - 2.0)

	high_a := ts_team(TRUESKILL_MU + 2.0)
	high_b := ts_team(TRUESKILL_MU - 2.0)
	testing.expect(t, trueskill_update(high_a[:], high_b[:], .Alpha))
	expected := high_a[0].mu - (TRUESKILL_MU + 2.0)

	testing.expect(t, upset > 0 && expected > 0, "both wins raise the winner")
	testing.expect(t, upset > expected, "an underdog win moves more than a favourite's")
}

@(test)
trueskill_draw_shifts_unequal_teams_toward_each_other :: proc(t: ^testing.T) {
	favorite := ts_team(TRUESKILL_MU + 2.0)
	underdog := ts_team(TRUESKILL_MU - 2.0)
	favorite_before := favorite[0].mu
	underdog_before := underdog[0].mu
	testing.expect(t, trueskill_update(favorite[:], underdog[:], .Draw))
	testing.expect(t, favorite[0].mu < favorite_before, "the favourite's mean drops after a draw")
	testing.expect(t, underdog[0].mu > underdog_before, "the underdog's mean rises after a draw")

	equal_a := ts_team(TRUESKILL_MU)
	equal_b := ts_team(TRUESKILL_MU)
	testing.expect(t, trueskill_update(equal_a[:], equal_b[:], .Draw))
	testing.expect_value(t, trueskill_mmr(equal_a[0].mu), i32(1000))
	testing.expect_value(t, trueskill_mmr(equal_b[0].mu), i32(1000))
}

@(test)
trueskill_ffa_round_win_moves_the_top_killer :: proc(t: ^testing.T) {
	ratings := [4]TrueSkill_Rating {
		{TRUESKILL_MU, TRUESKILL_SIGMA},
		{TRUESKILL_MU, TRUESKILL_SIGMA},
		{TRUESKILL_MU, TRUESKILL_SIGMA},
		{TRUESKILL_MU, TRUESKILL_SIGMA},
	}
	kills := [4]i64{10, 4, 4, 0}
	before := ratings[0].mu
	testing.expect(t, trueskill_ffa_update(ratings[:], kills[:]))
	testing.expect(t, ratings[0].mu > before, "the top killer's mean rises")
	testing.expect(t, ratings[3].mu < before, "the zero-kill player's mean falls")
	testing.expect(t, trueskill_mmr(ratings[0].mu) > 1000, "the top killer's deathmatch MMR rises")
	testing.expect(t, trueskill_mmr(ratings[3].mu) < 1000, "the last player's deathmatch MMR falls")
}

@(test)
trueskill_mmr_preserves_legacy_rating_on_migration :: proc(t: ^testing.T) {
	for mmr in ([4]i32{900, 1000, 1016, 1450}) {
		testing.expect_value(t, trueskill_mmr(trueskill_mu_from_mmr(mmr)), mmr)
	}
}

// A database from before TrueSkill has an accounts table without the two rating
// columns. Opening it adds them and turns the old displayed MMR into an equivalent
// TrueSkill mean, so existing ratings are not reset to 1000.
@(test)
gather_open_migrates_legacy_account_ratings :: proc(t: ^testing.T) {
	temp, temp_err := os.temp_directory(context.temp_allocator)
	testing.expectf(t, temp_err == nil, "temp directory: %v", temp_err)
	dir := utils.temp_path(temp, "soldatreloaded_trueskill_migration_test")
	os.remove_all(dir)
	os.make_directory_all(dir)
	defer os.remove_all(dir)
	db_path := utils.temp_path(dir, "gather.db")

	raw: ^Sqlite
	cpath := strings.clone_to_cstring(db_path, context.temp_allocator)
	testing.expect_value(t, sqlite3_open_v2(cpath, &raw, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
	testing.expect(t, gdb_exec(raw, `
		CREATE TABLE accounts (
			id            INTEGER PRIMARY KEY AUTOINCREMENT,
			username      TEXT NOT NULL COLLATE NOCASE UNIQUE,
			password_hash TEXT NOT NULL,
			created_at    INTEGER NOT NULL,
			mmr           INTEGER NOT NULL DEFAULT 1000,
			mmr_games     INTEGER NOT NULL DEFAULT 0,
			last_seen_at  INTEGER NOT NULL DEFAULT 0
		);
		INSERT INTO accounts (username, password_hash, created_at, mmr) VALUES ('Old', 'x', 1, 1450);
	`))
	sqlite3_close_v2(raw)

	db, opened := gather_db_open(db_path)
	testing.expect(t, opened, "the old database opens")
	defer gather_db_close(&db)
	stmt, prepared := gdb_prepare(db.conn, `SELECT mmr, mmr_mu, mmr_sigma FROM accounts WHERE username = 'Old'`)
	testing.expect(t, prepared)
	defer gdb_finalize(stmt)
	row, ok := gdb_step(stmt)
	testing.expect(t, ok && row, "the old account is still there")
	testing.expect_value(t, i32(gdb_col_i64(stmt, 0)), i32(1450))
	testing.expect(t, math.abs(gdb_col_f64(stmt, 1) - trueskill_mu_from_mmr(1450)) < 1e-9, "the legacy MMR becomes the matching mean")
	testing.expect(t, math.abs(gdb_col_f64(stmt, 2) - TRUESKILL_SIGMA) < 1e-6, "uncertainty starts at the TrueSkill default")
}

// An existing database with saved deathmatch rounds but no rating rows gets its
// separate deathmatch ladder backfilled on open.
@(test)
gather_open_backfills_deathmatch_ratings :: proc(t: ^testing.T) {
	temp, temp_err := os.temp_directory(context.temp_allocator)
	testing.expectf(t, temp_err == nil, "temp directory: %v", temp_err)
	dir := utils.temp_path(temp, "soldatreloaded_dm_rating_backfill_test")
	os.remove_all(dir)
	os.make_directory_all(dir)
	defer os.remove_all(dir)
	db_path := utils.temp_path(dir, "gather.db")

	db, opened := gather_db_open(db_path)
	testing.expect(t, opened, "the database opens")
	testing.expect(t, gdb_exec(db.conn, `
		INSERT INTO accounts (id, username, password_hash, created_at) VALUES (1, 'A', 'x', 1), (2, 'B', 'x', 1);
		INSERT INTO deathmatch_rounds (id, map_name, started_at, ended_at, duration_seconds, reason)
			VALUES (1, 'Arena', 1, 100, 99, 'time');
		INSERT INTO deathmatch_stats (round_id, account_id, username, kills, deaths)
			VALUES (1, 1, 'A', 5, 2), (1, 2, 'B', 2, 5);
	`))
	gather_db_close(&db)

	db, opened = gather_db_open(db_path)
	testing.expect(t, opened, "the database reopens with the backfill")
	defer gather_db_close(&db)
	count, _, count_ok := gtest_scalar(&db, "SELECT COUNT(*) FROM deathmatch_ratings", nil)
	testing.expect(t, count_ok)
	testing.expect_value(t, count, i64(2))
	winner_mmr, _, winner_ok := gtest_scalar(&db, "SELECT mmr FROM deathmatch_ratings WHERE account_id = 1", nil)
	testing.expect(t, winner_ok)
	testing.expect(t, winner_mmr > 1000, "the top killer's backfilled deathmatch MMR rises")
	loser_mmr, _, loser_ok := gtest_scalar(&db, "SELECT mmr FROM deathmatch_ratings WHERE account_id = 2", nil)
	testing.expect(t, loser_ok)
	testing.expect(t, loser_mmr < 1000, "the other player's backfilled deathmatch MMR falls")
}
