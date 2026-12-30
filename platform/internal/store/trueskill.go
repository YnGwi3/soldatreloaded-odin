package store

import "math"

// TrueSkill for 3v3 gathers, ported from apps/server/trueskill.odin. The gather server
// owns the live rating updates; the platform needs the same update to rebuild ratings
// after an admin deletes a gather. The constants, draw margin and clamping must stay in
// step with the Odin implementation.
const (
	trueSkillMu         = 25.0
	trueSkillSigma      = 25.0 / 3.0
	trueSkillBeta       = 25.0 / 6.0
	trueSkillTau        = 25.0 / 300.0
	trueSkillMMRBase    = 1000.0
	trueSkillMMRScale   = 8.0
	trueSkillMinSigma   = 0.1
	trueSkillDrawMargin = 0.125661
)

type trueSkillRating struct {
	Mu    float64
	Sigma float64
}

type trueSkillOutcome int

const (
	trueSkillAlpha trueSkillOutcome = iota
	trueSkillBravo
	trueSkillDraw
)

func trueSkillPDF(x float64) float64 {
	return math.Exp(-0.5*x*x) * 0.3989422804014327
}

func trueSkillCDF(x float64) float64 {
	return 0.5 * (1 + math.Erf(x*0.7071067811865476))
}

// trueSkillUpdate updates alpha and bravo in place. It returns false when a team is
// empty or the match variance is not positive.
func trueSkillUpdate(alpha, bravo []trueSkillRating, outcome trueSkillOutcome) bool {
	if len(alpha) == 0 || len(bravo) == 0 {
		return false
	}
	tau2 := trueSkillTau * trueSkillTau
	beta2 := trueSkillBeta * trueSkillBeta

	var alphaVarSum, bravoVarSum, alphaMuSum, bravoMuSum float64
	for _, r := range alpha {
		alphaVarSum += r.Sigma*r.Sigma + tau2
		alphaMuSum += r.Mu
	}
	for _, r := range bravo {
		bravoVarSum += r.Sigma*r.Sigma + tau2
		bravoMuSum += r.Mu
	}
	variance := alphaVarSum + bravoVarSum + float64(len(alpha)+len(bravo))*beta2
	if variance <= 0 {
		return false
	}
	s := math.Sqrt(variance)
	t := (alphaMuSum - bravoMuSum) / s

	var v, w float64
	switch outcome {
	case trueSkillAlpha:
		lower := trueSkillDrawMargin - t
		lambda := trueSkillPDF(lower) / trueSkillCDF(-lower)
		v = lambda
		w = lambda * (lambda - lower)
	case trueSkillBravo:
		lower := trueSkillDrawMargin + t
		lambda := trueSkillPDF(lower) / trueSkillCDF(-lower)
		v = -lambda
		w = lambda * (lambda - lower)
	case trueSkillDraw:
		lo := -trueSkillDrawMargin - t
		hi := trueSkillDrawMargin - t
		z := trueSkillCDF(hi) - trueSkillCDF(lo)
		if z > 1e-15 {
			lambda := (trueSkillPDF(lo) - trueSkillPDF(hi)) / z
			v = lambda
			w = (hi*trueSkillPDF(hi)-lo*trueSkillPDF(lo))/z + lambda*lambda
		}
	}
	if w < 0 {
		w = 0
	}
	if w > 1 {
		w = 1
	}

	for i := range alpha {
		oldVar := alpha[i].Sigma*alpha[i].Sigma + tau2
		alpha[i].Mu += oldVar / s * v
		newVar := oldVar * (1 - oldVar/variance*w)
		alpha[i].Sigma = math.Max(math.Sqrt(math.Max(newVar, 0)), trueSkillMinSigma)
	}
	for i := range bravo {
		oldVar := bravo[i].Sigma*bravo[i].Sigma + tau2
		bravo[i].Mu -= oldVar / s * v
		newVar := oldVar * (1 - oldVar/variance*w)
		bravo[i].Sigma = math.Max(math.Sqrt(math.Max(newVar, 0)), trueSkillMinSigma)
	}
	return true
}

// trueSkillDisplayMMR is the displayed integer MMR for a TrueSkill mean, clamped at
// zero as the gather server's save path does.
func trueSkillDisplayMMR(mu float64) int {
	mmr := int(math.Round(trueSkillMMRBase + (mu-trueSkillMu)*trueSkillMMRScale))
	if mmr < 0 {
		mmr = 0
	}
	return mmr
}

// trueSkillMuFromMMR is the mean that preserves a legacy displayed MMR when it is first
// migrated to TrueSkill.
func trueSkillMuFromMMR(mmr int) float64 {
	return trueSkillMu + (float64(mmr)-trueSkillMMRBase)/trueSkillMMRScale
}
