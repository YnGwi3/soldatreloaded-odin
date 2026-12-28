package web

import (
	"bytes"
	"fmt"
	"math"
	"net/http"
	"strings"
	"time"

	"soldatreloaded/platform/internal/store"
)

// MapInfo is one map in the gather map pool.
type MapInfo struct {
	File  string
	Name  string
	Blurb string
}

// mapPool is every competitive CTF map. Each gather exposes fifteen of them: the ten
// fixed classic maps plus five randomly drawn from the rest. The names are the .pms
// stems under assets/data/maps/.
func mapPool() []MapInfo {
	return []MapInfo{
		{"ctf_Aftermath", "Aftermath", "A post-blast layout of broken ground and long, exposed crossing lanes."},
		{"ctf_Amnesia", "Amnesia", "An open, flowing map with forgiving routes and plenty of flanking space."},
		{"ctf_Arabic", "Arabic", "Desert-town corridors where patience and grenade timing open the middle."},
		{"ctf_Ash", "Ash", "An ash-covered valley with long sightlines and a risky, open flag route."},
		{"ctf_B2b", "B2b", "A compact back-to-basics layout: straight lanes and constant close-range contact."},
		{"ctf_Blade", "Blade", "A classic fast CTF layout with sharp lanes and quick flag exchanges."},
		{"ctf_Bolanos", "Bolanos", "A remake of the classic that mixes tight interiors with a fast, open centre."},
		{"ctf_Campeche", "Campeche", "Tight corridors and a contested middle."},
		{"ctf_Catadon", "Catadon", "A wide, layered map that rewards route switching and coordinated pushes."},
		{"ctf_Chispas", "Chispas", "A fast Spark-inspired arena with bright open lanes and constant pressure."},
		{"ctf_Cobra", "Cobra", "A winding, snake-like course with choke points around every corner."},
		{"ctf_Death", "Death", "A dark, rugged arena built for close fights and aggressive flag runs."},
		{"ctf_Division", "Division", "A divided map with two distinct halves and a contest for the connecting routes."},
		{"ctf_Dropdown", "Dropdown", "Vertical drops and ledges that make falling and climbing part of every push."},
		{"ctf_Fl", "Fl", "Frozen Lake: open ice crossings with long shots and slippery commitments."},
		{"ctf_Flash", "Flash", "A fast, compact map that keeps rotations short and fights constant."},
		{"ctf_Guardian", "Guardian", "The classic gather map: fast, tight routes and a bridge that decides mid."},
		{"ctf_Hormone", "Hormone", "Tight, twisting passages with sudden close-range ambushes."},
		{"ctf_IceBeam", "IceBeam", "Open sightlines and a skeleton of routes that rewards coordination."},
		{"ctf_Mint", "Mint", "A small, slippery map where a single pick can turn a cap. Take care of your mental health and check in on your friends; if you're struggling, you are not alone."},
		{"ctf_newLaos", "newLaos", "A refreshed Laos layout with dense jungle routes and close-quarters gunfights."},
		{"ctf_newLava", "newLava", "A lava-flow layout where map control and safe escapes matter."},
		{"ctf_newLavaNB", "newLavaNB", "A faster newLava variant built around quick routes and constant movement."},
		{"ctf_Nuubia", "Nuubia", "An open desert map with winding dunes and long-range duels."},
		{"ctf_oldLava", "oldLava", "The original lava map: dangerous floors, tight ledges and classic escapes."},
		{"ctf_Omen", "Omen", "A moody, tight map where small mistakes snowball into flag losses."},
		{"ctf_Paradigm", "Paradigm", "A symmetrical, tactical layout with clear attack lanes and defendable bases."},
		{"ctf_Pod", "Pod", "A compact arena of close flag fights."},
		{"ctf_Razer", "Razer", "A sharp, narrow map that rewards quick aim and precise movement."},
		{"ctf_redshep", "redshep", "A wide, open layout with long routes and plenty of space to flank."},
		{"ctf_Rift", "Rift", "A split arena with a contested centre and two very different approaches."},
		{"ctf_Rotten", "Rotten", "Vertical, aggressive and built around flag throws and quick regroups."},
		{"ctf_Run", "Run", "A sprint-friendly map built for fast flag runs and quick returns."},
		{"ctf_Scorpion", "Scorpion", "A twisting desert arena with a dangerous sting in every corridor."},
		{"ctf_Snakebite", "Snakebite", "Tight, winding passages and a close, bite-sized battlefield."},
		{"ctf_Spark", "Spark", "Fast rotations and a midfield that rewards early pressure."},
		{"ctf_Steel", "Steel", "An industrial map of metal corridors, ledges and strong defensive angles."},
		{"ctf_Triumph", "Triumph", "A large, balanced map that rewards teamwork and coordinated map control."},
		{"ctf_Tv", "TV", "A compact studio-like layout with short lanes and fast rotations."},
		{"ctf_Tyrus", "Tyrus", "A classic vertical map with layered platforms and quick route changes."},
		{"ctf_Viet", "Viet", "Dense jungle cover and close-quarters fights with plenty of ambush spots."},
		{"ctf_Voland", "Voland", "A fortress-like map with narrow entries and strong holdout positions."},
		{"ctf_Wretch", "Wretch", "A warren of tight paths with punishing flag routes."},
		{"ctf_WretchNB", "WretchNB", "A stripped-back Wretch variant offering cleaner routes and raw duels."},
		{"ctf_X", "X", "A small, symmetrical cross-shaped arena where every lane meets in the middle."},
	}
}

// classicMapFiles are the ten maps always in a gather's pool.
var classicMapFiles = []string{
	"ctf_Guardian", "ctf_Rotten", "ctf_IceBeam", "ctf_Wretch", "ctf_newLava",
	"ctf_Mint", "ctf_Pod", "ctf_Spark", "ctf_Campeche", "ctf_Blade",
}

const poolRandomCount = 5

// classicPool returns the ten fixed classic maps in pool order.
func classicPool() []MapInfo {
	out := make([]MapInfo, 0, len(classicMapFiles))
	for _, file := range classicMapFiles {
		for _, entry := range mapPool() {
			if entry.File == file {
				out = append(out, entry)
				break
			}
		}
	}
	return out
}

// rotatingPool returns every pool map outside the fixed classic ten.
func rotatingPool() []MapInfo {
	out := make([]MapInfo, 0, len(mapPool())-len(classicMapFiles))
	for _, entry := range mapPool() {
		fixed := false
		for _, file := range classicMapFiles {
			if entry.File == file {
				fixed = true
				break
			}
		}
		if !fixed {
			out = append(out, entry)
		}
	}
	return out
}

func mapDisplayName(file string) string {
	for _, m := range mapPool() {
		if strings.EqualFold(m.File, file) {
			return m.Name
		}
	}
	name := file
	name = strings.TrimPrefix(name, "ctf_")
	return name
}

func mapLabel(file string) string { return mapDisplayName(file) }

func teamLabel(team string) string {
	switch strings.ToLower(team) {
	case "alpha":
		return "Alpha"
	case "bravo":
		return "Bravo"
	case "draw":
		return "Draw"
	case "":
		return "—"
	default:
		return team
	}
}

// outcome is a match or map result for one team: Win, Loss, Draw, or a dash before it is
// decided.
func outcome(winner, team string) string {
	switch strings.ToLower(winner) {
	case "":
		return "—"
	case "draw":
		return "Draw"
	}
	if strings.EqualFold(winner, team) {
		return "Win"
	}
	return "Loss"
}

func outcomeClass(winner, team string) string {
	switch strings.ToLower(outcome(winner, team)) {
	case "win":
		return "win"
	case "loss":
		return "loss"
	case "draw":
		return "draw"
	}
	return "none"
}

func formatDate(ts int64) string {
	if ts <= 0 {
		return "—"
	}
	return time.Unix(ts, 0).UTC().Format("2 Jan 2006")
}

func formatDateTime(ts int64) string {
	if ts <= 0 {
		return "—"
	}
	return time.Unix(ts, 0).UTC().Format("2 Jan 2006 15:04 UTC")
}

func formatPercent(v float64) string { return fmt.Sprintf("%.1f%%", v*100) }

func formatRatio(v float64) string { return fmt.Sprintf("%.2f", v) }

// formatDamage shows damage in thousands once it is large: 7627 becomes "7.6k".
func formatDamage(v float64) string {
	if math.Abs(v) < 1000 {
		return fmt.Sprintf("%.0f", v)
	}
	scaled := v / 1000
	if math.Abs(scaled) >= 10 {
		return fmt.Sprintf("%.0fk", scaled)
	}
	return fmt.Sprintf("%.1fk", scaled)
}

func initial(name string) string {
	if name == "" {
		return "?"
	}
	return strings.ToUpper(name[:1])
}

// factionLabel is the player-facing name of a profile faction.
func factionLabel(faction string) string {
	switch faction {
	case store.FactionCommunists:
		return "Communists"
	case store.FactionFascists:
		return "Fascists"
	default:
		return "No faction"
	}
}

// clanRoleLabel is the player-facing name of a member's role in a clan.
func clanRoleLabel(role string) string {
	switch role {
	case store.ClanRoleOwner:
		return "Owner"
	case store.ClanRoleMember:
		return "Member"
	default:
		return role
	}
}

func seq(n int) []int {
	out := make([]int, n)
	for i := range out {
		out[i] = i
	}
	return out
}

type Base struct {
	Title               string
	Description         string
	Path                string
	Account             *store.Account
	CSRF                string
	PublicURL           string
	GameAddress         string
	GatherAddress       string
	GatherMachAddress   string
	GatherBackupAddress string
	GitHubRepository    string
	Lang                string
}

func (s *Server) baseFor(w http.ResponseWriter, r *http.Request, title, description string) Base {
	return Base{
		Title:               title,
		Description:         description,
		Path:                r.URL.Path,
		Account:             s.webAccount(r),
		CSRF:                s.csrfToken(w, r),
		PublicURL:           s.cfg.PublicURL,
		GameAddress:         s.cfg.GameAddress,
		GatherAddress:       s.cfg.GatherAddress,
		GatherMachAddress:   s.cfg.GatherMachAddress,
		GatherBackupAddress: s.cfg.GatherBackupAddress,
		GitHubRepository:    s.cfg.GitHubRepository,
		Lang:                "en",
	}
}

func (s *Server) render(w http.ResponseWriter, r *http.Request, page string, status int, data any) {
	w.Header().Set("Cache-Control", "private, no-store")
	t, ok := s.pages[page]
	if !ok {
		http.Error(w, "template not found", http.StatusInternalServerError)
		return
	}
	var buf bytes.Buffer
	if err := t.ExecuteTemplate(&buf, page+".html", data); err != nil {
		s.log.Error("render page", "page", page, "err", err)
		http.Error(w, "internal server error", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	if status != 0 {
		w.WriteHeader(status)
	}
	_, _ = w.Write(buf.Bytes())
}

func (s *Server) notFound(w http.ResponseWriter, r *http.Request, message string) {
	data := struct {
		Base
		Message string
	}{
		Base:    s.baseFor(w, r, "Not found", "That page is not here."),
		Message: message,
	}
	s.render(w, r, "notfound", http.StatusNotFound, data)
}
