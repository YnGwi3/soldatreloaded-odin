package store

import (
	"context"
	"math"
	"sort"
	"strings"
)

// The per-round player rating, adapted from tin0ob/soldat-stats-web (assets/ctf_score.py
// and its docs/score.md). Every counted gather map is one round; a player's score for a
// span is the mean of their rounds' scores, never the rating of merged totals.
//
// The reference's objective lane measures a player's share of the actions inside each
// round. That flattening under-rewarded players whose main value is flag work (returning,
// carrying, stopping carriers and covering runs), so this version measures the absolute
// per-round flag impact against the league's per-player mean, with returns counted
// directly (return distance is not available in the database). The objective lane carries
// 70% of the blended score against 30% for damage, and the 1-10 presentation keeps the
// reference's mean 5.5 with a slightly wider 1.8-point standard deviation.
//
// Objective columns and weights:
//
//	captures 0.23, clean_caps 0.035, flag_carry_time 0.055, grabs 0.16, throws 0.115,
//	covering_kills 0.13, carrier_kills 0.09, returns 0.16, return_value 0.025.
const (
	ratingObjScale        = 25.0
	ratingDmgScale        = 25.0
	ratingShrinkK         = 0.25
	ratingKillsMix        = 0.5
	ratingObjectiveWeight = 0.70
	ratingDamageWeight    = 1.0 - ratingObjectiveWeight
	ratingScaleLo         = 1.0
	ratingScaleHi         = 10.0
	ratingScaleMid        = 5.5
	ratingScaleSD         = 1.8
	ratingSoftStart       = 0.8
)

var ratingObjWeights = [9]float64{0.23, 0.035, 0.055, 0.16, 0.115, 0.13, 0.09, 0.16, 0.025}

// Rating is a player's soldat-stats-web score averaged over their counted rounds.
type Rating struct {
	Score         float64 `json:"score"`
	DamageLane    float64 `json:"damage_lane"`
	ObjectiveLane float64 `json:"objective_lane"`
	Rounds        int     `json:"rounds"`
	MVPs          int     `json:"mvps"`
	Profile       string  `json:"profile"`
	// Style is kept as an alias of Profile for older API clients.
	Style       string `json:"style"`
	Provisional bool   `json:"provisional"`
}

// PerRound is a player's gather career as averages per counted round (completed map),
// matching the soldat-stats-web leaderboard: totals over different numbers of rounds do
// not compare.
type PerRound struct {
	Rounds           int     `json:"rounds"`
	Kills            float64 `json:"kills"`
	Deaths           float64 `json:"deaths"`
	Assists          float64 `json:"assists"`
	DamageDealt      float64 `json:"damage_dealt"`
	DamageTaken      float64 `json:"damage_taken"`
	Captures         float64 `json:"captures"`
	FlagGrabs        float64 `json:"flag_grabs"`
	FlagReturns      float64 `json:"flag_returns"`
	FlagDrops        float64 `json:"flag_drops"`
	FlagThrows       float64 `json:"flag_throws"`
	Headshots        float64 `json:"headshots"`
	ShotsFired       float64 `json:"shots_fired"`
	ShotsHit         float64 `json:"shots_hit"`
	CleanCaps        float64 `json:"clean_caps"`
	FlagCarrySeconds float64 `json:"flag_carry_seconds"`
	CarrierKills     float64 `json:"carrier_kills"`
	CoveringKills    float64 `json:"covering_kills"`
	ReturnValue      float64 `json:"return_value"`
}

// RoundScore is one player's score for one counted map, shown on gather pages.
type RoundScore struct {
	Score         float64
	DamageLane    float64
	ObjectiveLane float64
}

type ratingInput struct {
	accountID int64
	damage    float64
	taken     float64
	kills     float64
	deaths    float64
	assists   float64
	obj       [9]float64
}

type ratingRound struct {
	matchID   int64
	mapNumber int
	rows      []ratingInput
	damage    float64
	kills     float64
	obj       [9]float64
}

type ratingRowResult struct {
	accountID  int64
	matchID    int64
	mapNumber  int
	d          float64
	o          float64
	ol         float64
	raw        float64
	score      float64
	damageLane float64
	objective  float64
	kills      float64
	deaths     float64
	assists    float64
	captures   float64
	damage     float64
}

type roundAccountKey struct {
	matchID   int64
	mapNumber int
	accountID int64
}

type ratingTable struct {
	calibration struct {
		mu    [9]float64
		refs  [9]float64
		m     float64
		zsd   float64
		ssd   float64
		scale float64
		om    float64
	}
	accounts map[int64]Rating
	rounds   map[roundAccountKey]RoundScore
	// matchScores is each account's mean round score in a gather, and matchMVP its
	// winner: the best score average across all the gather's counted rounds.
	matchScores map[int64]map[int64]float64
	matchMVP    map[int64]int64
}

// ratingObjective extracts the nine objective figures from a player's map stats row.
func ratingObjective(captures, cleanCaps, carrySeconds, grabs, throws, coveringKills, carrierKills, returns int64, returnValue float64) [9]float64 {
	return [9]float64{
		float64(captures),
		float64(cleanCaps),
		float64(carrySeconds),
		float64(grabs),
		float64(throws),
		float64(coveringKills),
		float64(carrierKills),
		float64(returns),
		returnValue,
	}
}

func ratingMean(values []float64) float64 {
	if len(values) == 0 {
		return 0
	}
	sum := 0.0
	for _, v := range values {
		sum += v
	}
	return sum / float64(len(values))
}

func ratingPopulationSD(values []float64, mean float64) float64 {
	if len(values) == 0 {
		return 0
	}
	sum := 0.0
	for _, v := range values {
		d := v - mean
		sum += d * d
	}
	return math.Sqrt(sum / float64(len(values)))
}

func ratingSampleSD(values []float64, mean float64) float64 {
	if len(values) <= 1 {
		return ratingPopulationSD(values, mean)
	}
	sum := 0.0
	for _, v := range values {
		d := v - mean
		sum += d * d
	}
	return math.Sqrt(sum / float64(len(values)-1))
}

func ratingMedian(values []float64) float64 {
	if len(values) == 0 {
		return 0
	}
	sorted := append([]float64(nil), values...)
	sort.Float64s(sorted)
	mid := len(sorted) / 2
	if len(sorted)%2 == 1 {
		return sorted[mid]
	}
	return (sorted[mid-1] + sorted[mid]) / 2
}

// ratingTo10 maps a lane value onto the reference's 1-10 presentation scale: the field's
// mean sits at 5.5, one sample standard deviation is 1.5 points, and the ends are softly
// squeezed with a tanh knee so 1 and 10 stay reachable.
func ratingTo10(value, mean, sd float64) float64 {
	if sd <= 0 || math.IsNaN(sd) {
		return ratingScaleMid
	}
	mid := (ratingScaleHi + ratingScaleLo) / 2
	half := (ratingScaleHi - ratingScaleLo) / 2
	knee := ratingSoftStart * half
	x := ratingScaleMid + ratingScaleSD*(value-mean)/sd
	d := x - mid
	ad := math.Abs(d)
	if ad <= knee {
		return mid + d
	}
	return mid + math.Copysign(knee+(half-knee)*math.Tanh((ad-knee)/(half-knee)), d)
}

func ratingRound1(v float64) float64 {
	return math.Round(v*10) / 10
}

// ratingProfile turns the lane z-scores and the CTF role z-scores into one player
// profile. All-round players are strong on both lanes; otherwise the strongest role
// above a modest threshold wins: flag runner (captures, clean caps, carry, grabs,
// throws), defender (returns, carrier kills), support (covering kills and assists),
// damage (the damage lane) or objective (the objective lane). Everything else is
// balanced.
func ratingProfile(damage, objective, offense, defense, support float64) string {
	if damage > 0.35 && objective > 0.35 {
		return "all-round"
	}
	candidates := []struct {
		name  string
		score float64
	}{
		{"flag runner", offense},
		{"defender", defense},
		{"support", support},
		{"damage", damage},
		{"objective", objective},
	}
	best := candidates[0]
	for _, c := range candidates[1:] {
		if c.score > best.score {
			best = c
		}
	}
	if best.score > 0.25 {
		return best.name
	}
	return "balanced"
}

func ratingZScores(values []float64) []float64 {
	mean := ratingMean(values)
	sd := ratingPopulationSD(values, mean)
	out := make([]float64, len(values))
	if sd <= 0 {
		return out
	}
	for i, v := range values {
		out[i] = (v - mean) / sd
	}
	return out
}

// loadRatingTable reads every counted player-round and computes the reference's global
// calibration and every player's and round's rating.
func (s *Store) loadRatingTable(ctx context.Context) (*ratingTable, error) {
	table := &ratingTable{
		accounts:    make(map[int64]Rating),
		rounds:      make(map[roundAccountKey]RoundScore),
		matchScores: make(map[int64]map[int64]float64),
		matchMVP:    make(map[int64]int64),
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT pms.account_id, pms.damage_dealt, pms.damage_taken, pms.kills, pms.deaths, pms.assists,
		       pms.captures, pms.clean_caps, pms.flag_carry_seconds, pms.flag_grabs,
		       pms.flag_throws, pms.covering_kills, pms.carrier_kills, pms.flag_returns, pms.return_value,
		       pms.match_id, pms.map_number
		FROM player_map_stats pms
		JOIN matches m ON m.id = pms.match_id AND m.status = 'completed'
		JOIN match_maps mm ON mm.match_id = pms.match_id AND mm.map_number = pms.map_number
		ORDER BY pms.match_id, pms.map_number, pms.account_id`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var rounds []ratingRound
	var current *ratingRound
	var lastMatch, lastMap int64
	for rows.Next() {
		var accountID, matchID, mapNumber int64
		var damage, taken, kills, deaths, assists, captures, cleanCaps, carrySeconds, grabs, throws, covering, carrier, returns int64
		var returnValue float64
		if err := rows.Scan(&accountID, &damage, &taken, &kills, &deaths, &assists,
			&captures, &cleanCaps, &carrySeconds, &grabs, &throws, &covering, &carrier, &returns, &returnValue,
			&matchID, &mapNumber); err != nil {
			return nil, err
		}
		if current == nil || matchID != lastMatch || mapNumber != lastMap {
			rounds = append(rounds, ratingRound{matchID: matchID, mapNumber: int(mapNumber)})
			current = &rounds[len(rounds)-1]
			lastMatch, lastMap = matchID, mapNumber
		}
		row := ratingInput{
			accountID: accountID,
			damage:    float64(damage),
			taken:     float64(taken),
			kills:     float64(kills),
			deaths:    float64(deaths),
			assists:   float64(assists),
			obj:       ratingObjective(captures, cleanCaps, carrySeconds, grabs, throws, covering, carrier, returns, returnValue),
		}
		current.rows = append(current.rows, row)
		current.damage += row.damage
		current.kills += row.kills
		for c := range row.obj {
			current.obj[c] += row.obj[c]
		}
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}

	totalRows := 0
	for i := range rounds {
		totalRows += len(rounds[i].rows)
	}
	if totalRows == 0 {
		return table, nil
	}
	var mu [9]float64
	for i := range rounds {
		for _, row := range rounds[i].rows {
			for c := range row.obj {
				mu[c] += row.obj[c]
			}
		}
	}
	for c := range mu {
		mu[c] /= float64(totalRows)
	}
	var refs [9]float64
	for c := range refs {
		totals := make([]float64, len(rounds))
		for i := range rounds {
			totals[i] = rounds[i].obj[c]
		}
		refs[c] = math.Max(ratingMedian(totals), 1e-6)
	}
	table.calibration.mu = mu
	table.calibration.refs = refs

	ds := make([]float64, 0, totalRows)
	os := make([]float64, 0, totalRows)
	results := make([]ratingRowResult, 0, totalRows)
	type profileAccum struct {
		n       int
		assists float64
		obj     [9]float64
	}
	profiles := make(map[int64]*profileAccum)
	for ri := range rounds {
		round := &rounds[ri]
		for _, row := range round.rows {
			dtd := row.damage
			if row.taken > 0 {
				dtd = row.damage / row.taken
			}
			damageShare := 0.0
			if round.damage > 0 {
				damageShare = row.damage / round.damage
			}
			killsShare := 0.0
			if round.kills > 0 {
				killsShare = row.kills / round.kills
			}
			share := (1-ratingKillsMix)*damageShare + ratingKillsMix*killsShare
			d := share * ratingDmgScale * math.Sqrt(math.Max(dtd, 0))
			num, den := 0.0, 0.0
			for c := range row.obj {
				availability := 0.0
				if refs[c] > 0 {
					availability = math.Min(1, round.obj[c]/refs[c])
				}
				objShare := 0.0
				if mu[c] > 0 {
					objShare = (row.obj[c] + ratingShrinkK*mu[c]) / (6 * mu[c] * (1 + ratingShrinkK))
				}
				num += ratingObjWeights[c] * availability * objShare
				den += ratingObjWeights[c] * availability
			}
			o := ratingObjScale * (1.0 / 6.0)
			if den > 0 {
				o = ratingObjScale * num / den
			}
			ds = append(ds, d)
			os = append(os, o)
			results = append(results, ratingRowResult{
				accountID: row.accountID,
				matchID:   round.matchID,
				mapNumber: round.mapNumber,
				d:         d,
				o:         o,
				kills:     row.kills,
				deaths:    row.deaths,
				assists:   row.assists,
				captures:  row.obj[0],
				damage:    row.damage,
			})
			pa := profiles[row.accountID]
			if pa == nil {
				pa = &profileAccum{}
				profiles[row.accountID] = pa
			}
			pa.n++
			pa.assists += row.assists
			for c := range row.obj {
				pa.obj[c] += row.obj[c]
			}
		}
	}

	m := ratingMean(ds)
	sd := ratingPopulationSD(ds, m)
	zsd := sd
	if len(ds) > 1 {
		zsd = ratingSampleSD(ds, m)
	}
	if zsd <= 0 {
		zsd = sd
	}
	om := ratingMean(os)
	osd := ratingPopulationSD(os, om)
	scale := 1.0
	if osd > 0 {
		scale = sd / osd
	}
	raws := make([]float64, len(results))
	for i := range results {
		r := &results[i]
		r.ol = m + (r.o-om)*scale
		r.raw = m + ratingDamageWeight*(r.d-m) + ratingObjectiveWeight*(r.ol-m)
		raws[i] = r.raw
	}
	rmean := ratingMean(raws)
	ssd := ratingSampleSD(raws, rmean)
	if ssd <= 0 {
		ssd = 1
	}
	displaySD := zsd
	if displaySD <= 0 {
		displaySD = 1
	}

	type aggregate struct {
		n                int
		scoreSum         float64
		damageLaneSum    float64
		objectiveLaneSum float64
		zdSum, zoSum     float64
	}
	aggregates := make(map[int64]*aggregate)
	type gatherAggregate struct {
		n                 int
		scoreSum          float64
		kills, deaths     float64
		assists, captures float64
		damage            float64
	}
	gathers := make(map[int64]map[int64]*gatherAggregate)
	for i := range results {
		r := &results[i]
		r.raw = r.raw - rmean + m
		r.score = ratingRound1(ratingTo10(r.raw, m, ssd))
		r.damageLane = ratingTo10(r.d, m, displaySD)
		r.objective = ratingTo10(r.ol, m, displaySD)
		table.rounds[roundAccountKey{matchID: r.matchID, mapNumber: r.mapNumber, accountID: r.accountID}] = RoundScore{
			Score:         r.score,
			DamageLane:    r.damageLane,
			ObjectiveLane: r.objective,
		}
		gather := gathers[r.matchID]
		if gather == nil {
			gather = make(map[int64]*gatherAggregate)
			gathers[r.matchID] = gather
		}
		ga := gather[r.accountID]
		if ga == nil {
			ga = &gatherAggregate{}
			gather[r.accountID] = ga
		}
		ga.n++
		ga.scoreSum += r.score
		ga.kills += r.kills
		ga.deaths += r.deaths
		ga.assists += r.assists
		ga.captures += r.captures
		ga.damage += r.damage
		agg := aggregates[r.accountID]
		if agg == nil {
			agg = &aggregate{}
			aggregates[r.accountID] = agg
		}
		agg.n++
		agg.scoreSum += r.score
		agg.damageLaneSum += r.damageLane
		agg.objectiveLaneSum += r.objective
		agg.zdSum += (r.d - m) / displaySD
		agg.zoSum += (r.ol - m) / displaySD
	}
	// Each gather's MVP is the best average round score, with the server's tie-break.
	mvps := make(map[int64]int)
	for matchID, players := range gathers {
		scores := make(map[int64]float64, len(players))
		bestID := int64(0)
		var best *gatherAggregate
		bestSet := false
		for accountID, ga := range players {
			avg := ga.scoreSum / float64(ga.n)
			scores[accountID] = avg
			better := false
			switch {
			case !bestSet:
				better = true
			case avg != best.scoreSum/float64(best.n):
				better = avg > best.scoreSum/float64(best.n)
			case ga.kills != best.kills:
				better = ga.kills > best.kills
			case ga.assists != best.assists:
				better = ga.assists > best.assists
			case ga.captures != best.captures:
				better = ga.captures > best.captures
			case ga.damage != best.damage:
				better = ga.damage > best.damage
			case ga.deaths != best.deaths:
				better = ga.deaths < best.deaths
			default:
				better = accountID < bestID
			}
			if better {
				bestID, best, bestSet = accountID, ga, true
			}
		}
		table.matchScores[matchID] = scores
		if bestSet {
			table.matchMVP[matchID] = bestID
			mvps[bestID]++
		}
	}
	// Build CTF role profiles from per-account average objective actions, normalized
	// across the players who have counted rounds.
	ids := make([]int64, 0, len(aggregates))
	for accountID := range aggregates {
		ids = append(ids, accountID)
	}
	sort.Slice(ids, func(i, j int) bool { return ids[i] < ids[j] })
	type roleInputs struct {
		zd, zo  float64
		assists float64
		metrics [9]float64
	}
	raw := make(map[int64]*roleInputs, len(ids))
	metricValues := make([][]float64, 9)
	assistValues := make([]float64, 0, len(ids))
	for _, accountID := range ids {
		agg := aggregates[accountID]
		pa := profiles[accountID]
		n := float64(agg.n)
		ri := &roleInputs{
			zd:      agg.zdSum / n,
			zo:      agg.zoSum / n,
			assists: pa.assists / n,
		}
		for c := range ri.metrics {
			ri.metrics[c] = pa.obj[c] / n
			metricValues[c] = append(metricValues[c], ri.metrics[c])
		}
		assistValues = append(assistValues, ri.assists)
		raw[accountID] = ri
	}
	metricZ := make([][]float64, 9)
	for c := range metricZ {
		metricZ[c] = ratingZScores(metricValues[c])
	}
	assistZ := ratingZScores(assistValues)
	roleScores := make(map[int64][5]float64, len(ids))
	offenseWeight := ratingObjWeights[0] + ratingObjWeights[1] + ratingObjWeights[2] + ratingObjWeights[3] + ratingObjWeights[4]
	defenseWeight := ratingObjWeights[6] + ratingObjWeights[7]
	for i, accountID := range ids {
		offense := (ratingObjWeights[0]*metricZ[0][i] +
			ratingObjWeights[1]*metricZ[1][i] +
			ratingObjWeights[2]*metricZ[2][i] +
			ratingObjWeights[3]*metricZ[3][i] +
			ratingObjWeights[4]*metricZ[4][i]) / offenseWeight
		defense := (ratingObjWeights[6]*metricZ[6][i] +
			ratingObjWeights[7]*metricZ[7][i]) / defenseWeight
		support := 0.7*metricZ[5][i] + 0.3*assistZ[i]
		roleScores[accountID] = [5]float64{
			raw[accountID].zd,
			raw[accountID].zo,
			offense,
			defense,
			support,
		}
	}
	profilesByAccount := make(map[int64]string, len(ids))
	for _, accountID := range ids {
		roles := roleScores[accountID]
		profilesByAccount[accountID] = ratingProfile(roles[0], roles[1], roles[2], roles[3], roles[4])
	}
	for accountID, agg := range aggregates {
		n := float64(agg.n)
		profile := profilesByAccount[accountID]
		table.accounts[accountID] = Rating{
			Score:         agg.scoreSum / n,
			DamageLane:    agg.damageLaneSum / n,
			ObjectiveLane: agg.objectiveLaneSum / n,
			Rounds:        agg.n,
			MVPs:          mvps[accountID],
			Profile:       profile,
			Style:         profile,
			Provisional:   agg.n < 5,
		}
	}
	table.calibration.m = m
	table.calibration.zsd = zsd
	table.calibration.ssd = ssd
	table.calibration.scale = scale
	table.calibration.om = om
	return table, nil
}

func (t *ratingTable) accountRating(accountID int64) Rating {
	if t == nil {
		return Rating{}
	}
	return t.accounts[accountID]
}

func (t *ratingTable) roundScore(matchID int64, mapNumber int, accountID int64) (RoundScore, bool) {
	if t == nil {
		return RoundScore{}, false
	}
	score, ok := t.rounds[roundAccountKey{matchID: matchID, mapNumber: mapNumber, accountID: accountID}]
	return score, ok
}

// matchScoresFor returns each account's average round score in a gather.
func (t *ratingTable) matchScoresFor(matchID int64) map[int64]float64 {
	if t == nil {
		return nil
	}
	return t.matchScores[matchID]
}

// matchMVPAccount returns the gather's MVP account (best average round score).
func (t *ratingTable) matchMVPAccount(matchID int64) (int64, bool) {
	if t == nil {
		return 0, false
	}
	id, ok := t.matchMVP[matchID]
	return id, ok
}

// ratingForAccount loads the rating table and returns one account's rating. The table
// is small (one row per player per map); callers that need many accounts use
// loadRatingTable once and accountRating.
func (s *Store) ratingForAccount(ctx context.Context, accountID int64) (Rating, error) {
	table, err := s.loadRatingTable(ctx)
	if err != nil {
		return Rating{}, err
	}
	return table.accountRating(accountID), nil
}

func perRoundFromStats(st Stats) PerRound {
	if st.MapsPlayed <= 0 {
		return PerRound{}
	}
	n := float64(st.MapsPlayed)
	return PerRound{
		Rounds:           st.MapsPlayed,
		Kills:            float64(st.Kills) / n,
		Deaths:           float64(st.Deaths) / n,
		Assists:          float64(st.Assists) / n,
		DamageDealt:      float64(st.DamageDealt) / n,
		DamageTaken:      float64(st.DamageTaken) / n,
		Captures:         float64(st.Captures) / n,
		FlagGrabs:        float64(st.FlagGrabs) / n,
		FlagReturns:      float64(st.FlagReturns) / n,
		FlagDrops:        float64(st.FlagDrops) / n,
		FlagThrows:       float64(st.FlagThrows) / n,
		Headshots:        float64(st.Headshots) / n,
		ShotsFired:       float64(st.ShotsFired) / n,
		ShotsHit:         float64(st.ShotsHit) / n,
		CleanCaps:        float64(st.CleanCaps) / n,
		FlagCarrySeconds: float64(st.FlagCarrySeconds) / n,
		CarrierKills:     float64(st.CarrierKills) / n,
		CoveringKills:    float64(st.CoveringKills) / n,
		ReturnValue:      st.ReturnValue / n,
	}
}

// RatedAccount is one row of the gather leaderboard: the account and its stats with the
// per-round averages and rating filled in.
type RatedAccount struct {
	Account Account `json:"account"`
	Stats   Stats   `json:"stats"`
}

// Sort keys accepted by GatherLeaderboardBy. Unknown keys fall back to MMR.
const (
	GatherSortMMR    = "mmr"
	GatherSortScore  = "score"
	GatherSortHonour = "honour"
)

// NormalizeGatherSort returns the canonical sort key for the gather leaderboard:
// GatherSortScore, GatherSortHonour, or GatherSortMMR for empty or unknown input.
func NormalizeGatherSort(sortKey string) string {
	switch strings.ToLower(strings.TrimSpace(sortKey)) {
	case GatherSortScore:
		return GatherSortScore
	case GatherSortHonour:
		return GatherSortHonour
	default:
		return GatherSortMMR
	}
}

// gatherLeaderboardLimit clamps a requested row count: non-positive values use the default
// of 50 rows and anything above the 200-row cap is clamped to 200.
func gatherLeaderboardLimit(limit int) int {
	if limit <= 0 {
		return 50
	}
	if limit > 200 {
		return 200
	}
	return limit
}

// ratingScoresTied treats scores that differ only by floating-point noise as a tie. Round
// scores are tenths, so genuine score differences are far larger than this.
func ratingScoresTied(a, b float64) bool {
	return math.Abs(a-b) <= 1e-9
}

// gatherLeaderboardLess compares two leaderboard rows under a canonical sort key:
//
//   - mmr: MMR desc, then username asc.
//   - score: mean round score desc among players with at least one counted round, with
//     players without a counted round listed last, then MMR desc and username asc.
//   - honour: HonourScore desc (negative scores included), then MMR desc and username asc.
//
// Usernames compare case-insensitively, matching the old MMR board's tie-break.
func gatherLeaderboardLess(sortKey string, a, b RatedAccount) bool {
	switch sortKey {
	case GatherSortScore:
		aRated, bRated := a.Stats.Rating.Rounds > 0, b.Stats.Rating.Rounds > 0
		if aRated != bRated {
			return aRated
		}
		if aRated && !ratingScoresTied(a.Stats.Rating.Score, b.Stats.Rating.Score) {
			return a.Stats.Rating.Score > b.Stats.Rating.Score
		}
	case GatherSortHonour:
		if a.Account.HonourScore != b.Account.HonourScore {
			return a.Account.HonourScore > b.Account.HonourScore
		}
	}
	if a.Account.MMR != b.Account.MMR {
		return a.Account.MMR > b.Account.MMR
	}
	al, bl := strings.ToLower(a.Account.Username), strings.ToLower(b.Account.Username)
	if al != bl {
		return al < bl
	}
	if a.Account.Username != b.Account.Username {
		return a.Account.Username < b.Account.Username
	}
	return a.Account.ID < b.Account.ID
}

// GatherLeaderboard ranks accounts by MMR, then username, and fills in each account's
// stats with the soldat-stats-web rating and per-round averages. It is kept for callers
// that want the default MMR ordering; see GatherLeaderboardBy for the other orders.
func (s *Store) GatherLeaderboard(ctx context.Context, limit int) ([]RatedAccount, error) {
	return s.GatherLeaderboardBy(ctx, limit, GatherSortMMR)
}

// GatherLeaderboardBy ranks accounts by the requested sort key (mmr, score or honour,
// with empty or unknown values falling back to mmr) and fills in each account's stats with
// the soldat-stats-web rating and per-round averages. Only accounts that have played at
// least one completed gather are listed. limit defaults to 50 for non-positive values and
// is clamped to at most 200 rows.
func (s *Store) GatherLeaderboardBy(ctx context.Context, limit int, sortKey string) ([]RatedAccount, error) {
	limit = gatherLeaderboardLimit(limit)
	sortKey = NormalizeGatherSort(sortKey)
	table, err := s.loadRatingTable(ctx)
	if err != nil {
		return nil, err
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT `+accountColumns+`
		FROM accounts a
		`+accountHonourJoin+`
		ORDER BY a.username COLLATE NOCASE`)
	if err != nil {
		return nil, err
	}
	var accounts []Account
	for rows.Next() {
		a, err := scanAccount(rows)
		if err != nil {
			rows.Close()
			return nil, err
		}
		accounts = append(accounts, a)
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return nil, err
	}
	rows.Close()
	out := make([]RatedAccount, 0, len(accounts))
	for _, a := range accounts {
		st, err := s.statsTotalsFor(ctx, a.ID)
		if err != nil {
			return nil, err
		}
		// Leaderboards show players who have actually played a gather.
		if st.Matches == 0 {
			continue
		}
		st.PerRound = perRoundFromStats(st)
		st.Rating = table.accountRating(a.ID)
		out = append(out, RatedAccount{Account: a, Stats: st})
	}
	sort.SliceStable(out, func(i, j int) bool {
		return gatherLeaderboardLess(sortKey, out[i], out[j])
	})
	if len(out) > limit {
		out = out[:limit]
	}
	return out, nil
}
