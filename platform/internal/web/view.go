package web

import (
	"bytes"
	"fmt"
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

// mapPool is every installed CTF map. Each gather exposes fifteen of them: the nine fixed
// maps plus six randomly drawn from the rest. The names are the .pms stems under
// assets/data/maps/.
func mapPool() []MapInfo {
	fixed := []MapInfo{
		{"ctf_Guardian", "Guardian", "The classic gather map: fast, tight routes and a bridge that decides mid."},
		{"ctf_Rotten", "Rotten", "Vertical, aggressive and built around flag throws and quick regroups."},
		{"ctf_IceBeam", "IceBeam", "Open sightlines and a skeleton of routes that rewards coordination."},
		{"ctf_Wretch", "Wretch", "A warren of tight paths with punishing flag routes."},
		{"ctf_newLava", "newLava", "A lava-flow layout where map control and safe escapes matter."},
		{"ctf_Mint", "Mint", "A small, slippery map where a single pick can turn a cap."},
		{"ctf_Pod", "Pod", "A compact arena of close flag fights."},
		{"ctf_Spark", "Spark", "Fast rotations and a midfield that rewards early pressure."},
		{"ctf_Campeche", "Campeche", "Tight corridors and a contested middle."},
	}
	all := []string{
		"ctf_Aftermath", "ctf_Amnesia", "ctf_Arabic", "ctf_Ash", "ctf_B2b", "ctf_Blade",
		"ctf_Bolanos", "ctf_Campeche", "ctf_Catadon", "ctf_Cobra", "ctf_Crucifix",
		"ctf_Death", "ctf_Division", "ctf_Dropdown", "ctf_Equinox", "ctf_Fl", "ctf_Flash",
		"ctf_Guardian", "ctf_Hormone", "ctf_IceBeam", "ctf_Kampf", "ctf_Lanubya",
		"ctf_Laos", "ctf_Maya", "ctf_Mayapan", "ctf_MFM", "ctf_Mint", "ctf_newLaos",
		"ctf_newLava", "ctf_newLavaNB", "ctf_Nuubia", "ctf_oldLava", "ctf_Omen",
		"ctf_Paradigm", "ctf_Pod", "ctf_Raspberry", "ctf_Razer", "ctf_Rift", "ctf_Rotten",
		"ctf_Ruins", "ctf_Run", "ctf_Scorpion", "ctf_Snakebite", "ctf_Spark", "ctf_Steel",
		"ctf_Triumph", "ctf_Tv", "ctf_Tyrus", "ctf_Viet", "ctf_Voland", "ctf_Wretch",
		"ctf_WretchNB", "ctf_X",
	}
	out := make([]MapInfo, 0, len(all))
	for _, file := range all {
		known := false
		for _, entry := range fixed {
			if entry.File == file {
				out = append(out, entry)
				known = true
				break
			}
		}
		if known {
			continue
		}
		name := strings.TrimPrefix(file, "ctf_")
		switch file {
		case "ctf_Tv":
			name = "TV"
		case "ctf_B2b":
			name = "B2b"
		case "ctf_MFM":
			name = "MFM"
		}
		out = append(out, MapInfo{File: file, Name: name, Blurb: "In the rotating gather pool."})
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
	GatherBackupAddress string
	GitHubRepository    string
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
		GatherBackupAddress: s.cfg.GatherBackupAddress,
		GitHubRepository:    s.cfg.GitHubRepository,
	}
}

func (s *Server) render(w http.ResponseWriter, r *http.Request, page string, status int, data any) {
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
