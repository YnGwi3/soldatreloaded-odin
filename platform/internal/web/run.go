package web

import (
	"fmt"
	"net/http"
	"strings"

	"soldatreloaded/platform/internal/store"
)

type runLeaderboardData struct {
	Base
	ActiveTab string
	Mode      string
	ModeLabel string
	Rope      bool
	Maps      []store.RunMap
	Selected  string
	Board     store.RunMapBoard
	Ranking   []store.RunRankingEntry
}

func runModeOfPath(path string) (mode, label string) {
	if strings.HasSuffix(path, "/rope-mode") || strings.HasSuffix(path, "/rope") {
		return store.RopeRunMode, leaderboardTabRope
	}
	return store.RunMode, leaderboardTabRun
}

func validRunMode(mode string) bool {
	return mode == store.RunMode || mode == store.RopeRunMode
}

// runTimeText formats a run time in ticks: seconds and thousandths, or minutes first
// once there are any.
func runTimeText(ticks int) string {
	ms := (ticks*1000 + 30) / 60
	if ms < 0 {
		ms = 0
	}
	if ms >= 60_000 {
		return fmt.Sprintf("%d:%02d.%03d", ms/60_000, ms/1000%60, ms%1000)
	}
	return fmt.Sprintf("%d.%03d", ms/1000, ms%1000)
}

type runSummary struct {
	Points, Gold, Silver, Bronze int
}

// summarizeRun adds up the current podium places in one mode's profile rows.
func summarizeRun(entries []store.RunProfileEntry) runSummary {
	var s runSummary
	for _, entry := range entries {
		s.Points += entry.Points
		switch entry.Medal {
		case "gold":
			s.Gold++
		case "silver":
			s.Silver++
		case "bronze":
			s.Bronze++
		}
	}
	return s
}

func (s *Server) pageRunLeaderboard(w http.ResponseWriter, r *http.Request) {
	mode, label := runModeOfPath(r.URL.Path)
	maps, err := s.store.RunMaps(r.Context(), mode)
	if err != nil {
		s.log.Error("run maps", "err", err)
		http.Error(w, "could not read the run leaderboard", http.StatusInternalServerError)
		return
	}
	ranking, err := s.store.RunLeaderboard(r.Context(), mode, 100)
	if err != nil {
		s.log.Error("run ranking", "err", err)
		http.Error(w, "could not read the run leaderboard", http.StatusInternalServerError)
		return
	}
	if err := s.protectRunRanks(r.Context(), s.viewerAccountID(r), ranking); err != nil {
		s.log.Error("run ranking privacy", "err", err)
		http.Error(w, "could not check leaderboard privacy", http.StatusInternalServerError)
		return
	}
	selected := r.URL.Query().Get("map")
	if selected == "" && len(maps) > 0 {
		selected = maps[0].Map
	}
	board, err := s.store.RunMapBoard(r.Context(), mode, selected, 100)
	if err != nil {
		s.log.Error("run map board", "err", err)
		http.Error(w, "could not read the run map board", http.StatusInternalServerError)
		return
	}
	if err := s.protectRunTimes(r.Context(), s.viewerAccountID(r), board.Entries); err != nil {
		s.log.Error("run map privacy", "err", err)
		http.Error(w, "could not check leaderboard privacy", http.StatusInternalServerError)
		return
	}
	description := "The Soldat Reloaded run-mode mini-game leaderboard: gold, silver and bronze on each CTF map, 3/2/1 points and the global ranking."
	if mode == store.RopeRunMode {
		description = "The Soldat Reloaded rope-mode mini-game leaderboard: gold, silver and bronze on each CTF map, 3/2/1 points and the global ranking."
	}
	s.render(w, r, "run_leaderboard", http.StatusOK, runLeaderboardData{
		Base:      s.baseFor(w, r, label+" leaderboard — Soldat Reloaded", description),
		ActiveTab: label,
		Mode:      mode,
		ModeLabel: label,
		Rope:      mode == store.RopeRunMode,
		Maps:      maps,
		Selected:  selected,
		Board:     board,
		Ranking:   ranking,
	})
}

type runAPIResponse struct {
	Mode        string                  `json:"mode"`
	Maps        []store.RunMap          `json:"maps"`
	Leaderboard []store.RunRankingEntry `json:"leaderboard"`
}

func (s *Server) apiRun(w http.ResponseWriter, r *http.Request) {
	query := r.URL.Query()
	mode := query.Get("mode")
	if mode == "" {
		mode = store.RunMode
	}
	if !validRunMode(mode) {
		writeError(w, http.StatusBadRequest, "mode is run or rope")
		return
	}
	if mapName := strings.TrimSpace(query.Get("map")); mapName != "" {
		board, err := s.store.RunMapBoard(r.Context(), mode, mapName, 100)
		if err != nil {
			writeError(w, http.StatusInternalServerError, "could not read the run map board")
			return
		}
		if err := s.protectRunTimes(r.Context(), s.viewerAccountID(r), board.Entries); err != nil {
			writeError(w, http.StatusInternalServerError, "could not check leaderboard privacy")
			return
		}
		writeJSON(w, http.StatusOK, board)
		return
	}
	maps, err := s.store.RunMaps(r.Context(), mode)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "could not read the run maps")
		return
	}
	ranking, err := s.store.RunLeaderboard(r.Context(), mode, 100)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "could not read the run leaderboard")
		return
	}
	if err := s.protectRunRanks(r.Context(), s.viewerAccountID(r), ranking); err != nil {
		writeError(w, http.StatusInternalServerError, "could not check leaderboard privacy")
		return
	}
	writeJSON(w, http.StatusOK, runAPIResponse{Mode: mode, Maps: maps, Leaderboard: ranking})
}
