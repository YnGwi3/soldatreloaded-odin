package server

import "core:math"

// TrueSkill for 3v3 gathers. Unlike Elo, it treats the two teams as sums of individual
// skills, so a win moves each player by their own uncertainty and the expected result.
// Each account stores mu/sigma in accounts.mmr_mu/accounts.mmr_sigma; accounts.mmr is
// the displayed 1000-scale number derived from mu. The platform, the reset tool and
// this file must keep the same defaults, scale and columns.

TRUESKILL_MU :: 25.0
TRUESKILL_SIGMA :: 25.0 / 3.0
TRUESKILL_BETA :: 25.0 / 6.0
TRUESKILL_TAU :: 25.0 / 300.0
TRUESKILL_MMR_BASE :: 1000.0
TRUESKILL_MMR_SCALE :: 8.0 // displayed MMR = BASE + (mu - MU) * SCALE
TRUESKILL_MIN_SIGMA :: 0.1
// A 10% draw rate: Phi^-1(0.55) in standardized match-difference units.
TRUESKILL_DRAW_MARGIN :: 0.125661

TrueSkill_Rating :: struct {
	mu:    f64,
	sigma: f64,
}

TrueSkill_Outcome :: enum {
	Alpha,
	Bravo,
	Draw,
}

// The displayed gather MMR for a TrueSkill mean.
trueskill_mmr :: proc(mu: f64) -> i32 {
	return i32(math.round(TRUESKILL_MMR_BASE + (mu - TRUESKILL_MU) * TRUESKILL_MMR_SCALE))
}

// The mean that preserves an old Elo MMR when an account is first migrated.
trueskill_mu_from_mmr :: proc(mmr: i32) -> f64 {
	return TRUESKILL_MU + (f64(mmr) - TRUESKILL_MMR_BASE) / TRUESKILL_MMR_SCALE
}

@(private = "file")
ts_pdf :: proc(x: f64) -> f64 {
	return math.exp(-0.5 * x * x) * 0.3989422804014327 // 1 / sqrt(2*pi)
}

@(private = "file")
ts_cdf :: proc(x: f64) -> f64 {
	return 0.5 * (1.0 + math.erf(x * 0.7071067811865476)) // x / sqrt(2)
}

// TrueSkill two-team update in place. The team performance noise is the sum of the
// players' beta^2 terms, each skill gains tau^2 of dynamics before the match, and the
// truncated Gaussian gives the mean/variance update. A draw uses a standardized margin
// so draws are about 10% of equal matches. Returns false for an empty team or a
// non-positive variance.
trueskill_update :: proc(alpha, bravo: []TrueSkill_Rating, outcome: TrueSkill_Outcome) -> bool {
	if len(alpha) == 0 || len(bravo) == 0 do return false
	tau2 := TRUESKILL_TAU * TRUESKILL_TAU
	beta2 := TRUESKILL_BETA * TRUESKILL_BETA

	alpha_var_sum, bravo_var_sum: f64
	alpha_mu_sum, bravo_mu_sum: f64
	for r in alpha {
		alpha_var_sum += r.sigma * r.sigma + tau2
		alpha_mu_sum += r.mu
	}
	for r in bravo {
		bravo_var_sum += r.sigma * r.sigma + tau2
		bravo_mu_sum += r.mu
	}
	variance := alpha_var_sum + bravo_var_sum + f64(len(alpha) + len(bravo)) * beta2
	if variance <= 0 do return false
	s := math.sqrt(variance)
	t := (alpha_mu_sum - bravo_mu_sum) / s

	v, w: f64
	switch outcome {
	case .Alpha:
		lower := TRUESKILL_DRAW_MARGIN - t
		lambda := ts_pdf(lower) / ts_cdf(-lower)
		v = lambda
		w = lambda * (lambda - lower)
	case .Bravo:
		lower := TRUESKILL_DRAW_MARGIN + t
		lambda := ts_pdf(lower) / ts_cdf(-lower)
		v = -lambda
		w = lambda * (lambda - lower)
	case .Draw:
		lo := -TRUESKILL_DRAW_MARGIN - t
		hi := TRUESKILL_DRAW_MARGIN - t
		z := ts_cdf(hi) - ts_cdf(lo)
		if z > 1e-15 {
			lambda := (ts_pdf(lo) - ts_pdf(hi)) / z
			v = lambda
			w = (hi * ts_pdf(hi) - lo * ts_pdf(lo)) / z + lambda * lambda
		}
	}
	if w < 0 do w = 0
	if w > 1 do w = 1

	for &r in alpha {
		old_var := r.sigma * r.sigma + tau2
		r.mu += old_var / s * v
		new_var := old_var * (1.0 - old_var / variance * w)
		r.sigma = max(math.sqrt(max(new_var, 0.0)), TRUESKILL_MIN_SIGMA)
	}
	for &r in bravo {
		old_var := r.sigma * r.sigma + tau2
		r.mu -= old_var / s * v
		new_var := old_var * (1.0 - old_var / variance * w)
		r.sigma = max(math.sqrt(max(new_var, 0.0)), TRUESKILL_MIN_SIGMA)
	}
	return true
}

// Free-for-all TrueSkill for the waiting-room deathmatch: compare every pair by the
// round's kill order (ties are draws), then average the pairwise updates. Each player's
// movement is still their own sigma, so a round win over stronger players moves more.
trueskill_ffa_update :: proc(ratings: []TrueSkill_Rating, kills: []i64) -> bool {
	n := len(ratings)
	if n != len(kills) || n > MAX_PLAYERS do return false
	if n < 2 do return true
	old, updated: [MAX_PLAYERS]TrueSkill_Rating
	for i in 0 ..< n do old[i] = ratings[i]
	for i in 0 ..< n {
		sum_mu, sum_var: f64
		for j in 0 ..< n {
			if i == j do continue
			a := [1]TrueSkill_Rating{old[i]}
			b := [1]TrueSkill_Rating{old[j]}
			outcome: TrueSkill_Outcome = .Draw
			if kills[i] > kills[j] do outcome = .Alpha
			else if kills[i] < kills[j] do outcome = .Bravo
			if !trueskill_update(a[:], b[:], outcome) do return false
			sum_mu += a[0].mu - old[i].mu
			sum_var += a[0].sigma * a[0].sigma - old[i].sigma * old[i].sigma
		}
		pairs := f64(n - 1)
		updated[i].mu = old[i].mu + sum_mu / pairs
		new_var := old[i].sigma * old[i].sigma + sum_var / pairs
		updated[i].sigma = max(math.sqrt(max(new_var, 0.0)), TRUESKILL_MIN_SIGMA)
	}
	for i in 0 ..< n do ratings[i] = updated[i]
	return true
}
