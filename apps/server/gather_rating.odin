package server

import "core:log"
import "core:math"
import "core:slice"

// The gather screen's rating, the same adapted soldat-stats-web score the platform
// computes (platform/internal/store/rating.go): every counted map is one round, the
// damage and absolute flag-impact lanes are calibrated over every completed player-round
// in the database, blended (70% objective, 30% damage) and presented on the 1-10 scale.
// The server runs it when a gather finishes so the in-game stats screen and MVP use the
// same score as the website.

@(private = "file", rodata)
gather_rating_weights := [9]f64{0.23, 0.035, 0.055, 0.16, 0.115, 0.13, 0.09, 0.16, 0.025}

GATHER_RATING_OBJECTIVE_WEIGHT :: 0.70
GATHER_RATING_DAMAGE_WEIGHT :: 0.30

@(private = "file")
Rating_Input :: struct {
	account_id: i64,
	match_id:   i64,
	round:      int,
	damage:     f64,
	taken:      f64,
	kills:      f64,
	obj:        [9]f64,
}

@(private = "file")
Rating_Round :: struct {
	match_id:   i64,
	map_number: i32,
	damage:     f64,
	kills:      f64,
	obj:        [9]f64,
}

@(private = "file")
Rating_Result :: struct {
	account_id: i64,
	match_id:   i64,
	d:          f64,
	o:          f64,
	ol:         f64,
	raw:        f64,
}

@(private = "file")
gather_rating_mean :: proc(values: []f64) -> f64 {
	if len(values) == 0 do return 0
	sum := 0.0
	for v in values do sum += v
	return sum / f64(len(values))
}

@(private = "file")
gather_rating_pop_sd :: proc(values: []f64, mean: f64) -> f64 {
	if len(values) == 0 do return 0
	sum := 0.0
	for v in values {
		d := v - mean
		sum += d * d
	}
	return math.sqrt(sum / f64(len(values)))
}

@(private = "file")
gather_rating_sample_sd :: proc(values: []f64, mean: f64) -> f64 {
	if len(values) <= 1 do return gather_rating_pop_sd(values, mean)
	sum := 0.0
	for v in values {
		d := v - mean
		sum += d * d
	}
	return math.sqrt(sum / f64(len(values)-1))
}

@(private = "file")
gather_rating_median :: proc(values: []f64) -> f64 {
	if len(values) == 0 do return 0
	sorted := make([]f64, len(values))
	defer delete(sorted)
	copy(sorted, values)
	slice.sort(sorted)
	mid := len(sorted) / 2
	if len(sorted) % 2 == 1 do return sorted[mid]
	return (sorted[mid-1] + sorted[mid]) / 2
}

@(private = "file")
gather_rating_to10 :: proc(value, mean, sd: f64) -> f64 {
	if sd <= 0 || math.is_nan(sd) do return 5.5
	mid := (10.0 + 1.0) / 2
	half := (10.0 - 1.0) / 2
	knee := 0.8 * half
	x := 5.5 + 1.8 * (value - mean) / sd
	d := x - mid
	ad := math.abs(d)
	if ad <= knee do return mid + d
	return mid + math.copy_sign(knee + (half - knee) * math.tanh((ad - knee) / (half - knee)), d)
}

// Compute every roster player's mean 1-10 rating over this gather's maps and store it in
// g.series_rating. False (with rating_ready left false) if the database read fails; the
// caller then falls back to the old MVP formula.
gather_compute_series_ratings :: proc(sv: ^Server) -> bool {
	g := &sv.gather
	g.rating_ready = false
	for i in 0 ..< MAX_PLAYERS do g.series_rating[i] = 0
	if g.db.conn == nil do return false
	stmt, prepared := gdb_prepare(g.db.conn, `
		SELECT pms.match_id, pms.map_number, pms.account_id,
		       pms.damage_dealt, pms.damage_taken, pms.kills,
		       pms.captures, pms.clean_caps, pms.flag_carry_seconds,
		       pms.flag_grabs, pms.flag_throws, pms.covering_kills,
		       pms.carrier_kills, pms.flag_returns, pms.return_value
		FROM player_map_stats pms
		JOIN matches m ON m.id = pms.match_id AND m.status = 'completed'
		JOIN match_maps mm ON mm.match_id = pms.match_id AND mm.map_number = pms.map_number
		ORDER BY pms.match_id, pms.map_number, pms.account_id`)
	if !prepared || stmt == nil do return false
	defer gdb_finalize(stmt)
	inputs := make([dynamic]Rating_Input)
	rounds := make([dynamic]Rating_Round)
	defer delete(inputs)
	defer delete(rounds)
	last_match: i64 = -1
	last_map: i32 = -1
	for {
		has_row, ok := gdb_step(stmt)
		if !ok {
			log.error("gather rating: the player-round query failed")
			return false
		}
		if !has_row do break
		match_id := gdb_col_i64(stmt, 0)
		map_number := i32(gdb_col_i64(stmt, 1))
		account_id := gdb_col_i64(stmt, 2)
		if len(rounds) == 0 || match_id != last_match || map_number != last_map {
			append(&rounds, Rating_Round{match_id = match_id, map_number = map_number})
			last_match, last_map = match_id, map_number
		}
		round_index := len(rounds) - 1
		input := Rating_Input{
			account_id = account_id,
			match_id   = match_id,
			round      = round_index,
			damage     = gdb_col_f64(stmt, 3),
			taken      = gdb_col_f64(stmt, 4),
			kills      = gdb_col_f64(stmt, 5),
			obj        = {
				gdb_col_f64(stmt, 6),
				gdb_col_f64(stmt, 7),
				gdb_col_f64(stmt, 8),
				gdb_col_f64(stmt, 9),
				gdb_col_f64(stmt, 10),
				gdb_col_f64(stmt, 11),
				gdb_col_f64(stmt, 12),
				gdb_col_f64(stmt, 13),
				gdb_col_f64(stmt, 14),
			},
		}
		append(&inputs, input)
		rnd := &rounds[round_index]
		rnd.damage += input.damage
		rnd.kills += input.kills
		for c in 0 ..< 9 do rnd.obj[c] += input.obj[c]
	}
	if len(inputs) == 0 || len(rounds) == 0 do return false

	mu: [9]f64
	for input in inputs {
		for c in 0 ..< 9 do mu[c] += input.obj[c]
	}
	for c in 0 ..< 9 do mu[c] /= f64(len(inputs))
	refs: [9]f64
	for c in 0 ..< 9 {
		values := make([]f64, len(rounds))
		for i in 0 ..< len(rounds) do values[i] = rounds[i].obj[c]
		refs[c] = max(gather_rating_median(values), 1e-6)
		delete(values)
	}

	results := make([dynamic]Rating_Result, 0, len(inputs))
	ds := make([dynamic]f64, 0, len(inputs))
	os := make([dynamic]f64, 0, len(inputs))
	defer delete(results)
	defer delete(ds)
	defer delete(os)
	for input in inputs {
		rnd := &rounds[input.round]
		dtd := input.damage
		if input.taken > 0 do dtd = input.damage / input.taken
		damage_share := 0.0
		if rnd.damage > 0 do damage_share = input.damage / rnd.damage
		kills_share := 0.0
		if rnd.kills > 0 do kills_share = input.kills / rnd.kills
		share := (1 - 0.5) * damage_share + 0.5 * kills_share
		d := share * 25 * math.sqrt(max(dtd, 0))
		num, den := 0.0, 0.0
		for c in 0 ..< 9 {
			availability := 0.0
			if refs[c] > 0 do availability = min(1.0, rnd.obj[c] / refs[c])
			obj_share := 0.0
			if mu[c] > 0 do obj_share = (input.obj[c] + 0.25 * mu[c]) / (6 * mu[c] * 1.25)
			num += gather_rating_weights[c] * availability * obj_share
			den += gather_rating_weights[c] * availability
		}
		o := 25.0 / 6.0
		if den > 0 do o = 25 * num / den
		append(&ds, d)
		append(&os, o)
		append(&results, Rating_Result{account_id = input.account_id, match_id = input.match_id, d = d, o = o})
	}
	m := gather_rating_mean(ds[:])
	sd := gather_rating_pop_sd(ds[:], m)
	zsd := sd
	if len(ds) > 1 do zsd = gather_rating_sample_sd(ds[:], m)
	if zsd <= 0 do zsd = sd
	om := gather_rating_mean(os[:])
	osd := gather_rating_pop_sd(os[:], om)
	scale := 1.0
	if osd > 0 do scale = sd / osd
	raws := make([dynamic]f64, 0, len(results))
	defer delete(raws)
	for &result in results {
		result.ol = m + (result.o - om) * scale
		result.raw = m + GATHER_RATING_DAMAGE_WEIGHT * (result.d - m) +
			GATHER_RATING_OBJECTIVE_WEIGHT * (result.ol - m)
		append(&raws, result.raw)
	}
	rmean := gather_rating_mean(raws[:])
	ssd := gather_rating_sample_sd(raws[:], rmean)
	if ssd <= 0 do ssd = 1

	sums: [MAX_PLAYERS]f64
	counts: [MAX_PLAYERS]int
	for &result in results {
		if result.match_id != g.match_id do continue
		score := math.round(gather_rating_to10(result.raw - rmean + m, m, ssd) * 10) / 10
		for i in 0 ..< g.roster_count {
			slot := g.roster[i]
			if g.series_accounts[slot] != result.account_id do continue
			sums[slot] += score
			counts[slot] += 1
			break
		}
	}
	for i in 0 ..< g.roster_count {
		slot := g.roster[i]
		if counts[slot] > 0 do g.series_rating[slot] = sums[slot] / f64(counts[slot])
	}
	g.rating_ready = true
	return true
}
