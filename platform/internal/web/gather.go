package web

import (
	"errors"
	"fmt"
	"math"
	"net/http"
	"strconv"
	"strings"

	"soldatreloaded/platform/internal/store"
)

type gatherPageData struct {
	Base
	Gather store.GatherDetail
	Maps   []gatherPageMap
}

type gatherPageMap struct {
	Number      int
	Name        string
	Label       string
	File        string
	PickTeam    string
	PickKind    string
	WinnerTeam  string
	AlphaCaps   int
	BravoCaps   int
	Duration    string
	HasMap      bool
	Bounds      MapBounds
	Aspect      float64
	Radius      float64
	Players     []gatherPagePlayer
	HeatPlayers []gatherHeatPlayer
	Events      []gatherMapEventView
	HeatPrivate bool
}

type gatherPagePlayer struct {
	AccountID        int64
	Username         string
	Team             string
	Kills            int
	Deaths           int
	Assists          int
	DamageDealt      int
	DamageTaken      int
	Captures         int
	FlagGrabs        int
	FlagReturns      int
	Headshots        int
	CleanCaps        int
	FlagCarrySeconds int
	KDRatio          string
	Accuracy         string
	Headshot         string
	Score            string
	Private          bool
}

type gatherHeatPlayer struct {
	AccountID int64
	Username  string
	Team      string
}

type gatherMapEventView struct {
	AccountID int64
	Team      string
	Kind      string
	X         float64
	Y         float64
	Fill      string
}

func gatherEventColor(kind string) string {
	switch kind {
	case "kill":
		return "#ff4d4d"
	case "death":
		return "#dbe6f5"
	case "capture":
		return "#2ee6a0"
	case "grab":
		return "#35c8ff"
	case "return":
		return "#ffd34d"
	}
	return "#ffffff"
}

func gatherDuration(seconds int) string {
	if seconds <= 0 {
		return "—"
	}
	return fmt.Sprintf("%d:%02d", seconds/60, seconds%60)
}

func gatherRatio(a, b int) string {
	if b <= 0 {
		if a > 0 {
			return "INF"
		}
		return "0.00"
	}
	return fmt.Sprintf("%.2f", float64(a)/float64(b))
}

func gatherPercent(a, b int) string {
	if b <= 0 {
		return "—"
	}
	p := float64(a) * 100 / float64(b)
	if p > 100 {
		p = 100
	}
	return fmt.Sprintf("%.0f%%", p)
}

func gatherScoreText(score float64) string {
	if score <= 0 {
		return "—"
	}
	return fmt.Sprintf("%.1f", score)
}

func (s *Server) pageGather(w http.ResponseWriter, r *http.Request) {
	id, err := strconv.ParseInt(strings.TrimSpace(r.PathValue("id")), 10, 64)
	if err != nil || id <= 0 {
		s.notFound(w, r, "No gather has that number.")
		return
	}
	g, err := s.store.GatherDetailFor(r.Context(), id)
	if errors.Is(err, store.ErrNotFound) {
		s.notFound(w, r, "No completed gather has that number.")
		return
	}
	if err != nil {
		s.log.Error("gather detail", "err", err)
		http.Error(w, "could not read the gather", http.StatusInternalServerError)
		return
	}
	viewerID := s.viewerAccountID(r)
	privatePlayers := make(map[int64]bool, len(g.Players))
	for _, player := range g.Players {
		visible, err := s.profileVisible(r.Context(), viewerID, player.AccountID)
		if err != nil {
			s.log.Error("gather player privacy", "err", err)
			http.Error(w, "could not check gather privacy", http.StatusInternalServerError)
			return
		}
		privatePlayers[player.AccountID] = !visible
	}
	for i := range g.Players {
		g.Players[i].Private = privatePlayers[g.Players[i].AccountID]
	}
	data := gatherPageData{
		Base: s.baseFor(w, r, fmt.Sprintf("Gather #%d — Soldat Reloaded", g.ID),
			fmt.Sprintf("Gather #%d results, maps and player stats: %d-%d %s.", g.ID, g.AlphaWins, g.BravoWins, g.Winner)),
		Gather: g,
	}
	bounds := mapBounds()
	for _, m := range g.Maps {
		vm := gatherPageMap{
			Number: m.Number, Name: m.Name, Label: mapDisplayName(m.Name), File: m.Name,
			PickTeam: m.PickTeam, PickKind: m.PickKind, WinnerTeam: m.WinnerTeam,
			AlphaCaps: m.AlphaCaps, BravoCaps: m.BravoCaps, Duration: gatherDuration(m.DurationSeconds),
		}
		for _, player := range g.Players {
			if privatePlayers[player.AccountID] {
				vm.HeatPrivate = true
				break
			}
		}
		if b, ok := bounds[m.Name]; ok && b.Width > 0 && b.Height > 0 {
			vm.HasMap = true
			vm.Bounds = b
			vm.Aspect = b.Width / b.Height
			vm.Radius = math.Max(b.Width, b.Height) * 0.008
		}
		seen := map[int64]bool{}
		accountTeam := map[int64]string{}
		for _, p := range m.Players {
			vm.Players = append(vm.Players, gatherPagePlayer{
				AccountID: p.AccountID, Username: p.Username, Team: p.Team,
				Private: privatePlayers[p.AccountID],
				Kills:   p.Kills, Deaths: p.Deaths, Assists: p.Assists,
				DamageDealt: p.DamageDealt, DamageTaken: p.DamageTaken,
				Captures: p.Captures, FlagGrabs: p.FlagGrabs, FlagReturns: p.FlagReturns,
				Headshots: p.Headshots, CleanCaps: p.CleanCaps, FlagCarrySeconds: p.FlagCarrySeconds,
				KDRatio:  gatherRatio(p.Kills, p.Deaths),
				Accuracy: gatherPercent(p.ShotsHit, p.ShotsFired),
				Headshot: gatherPercent(p.Headshots, p.ShotsHit),
				Score:    gatherScoreText(p.Score),
			})
			accountTeam[p.AccountID] = p.Team
			if !seen[p.AccountID] {
				seen[p.AccountID] = true
				vm.HeatPlayers = append(vm.HeatPlayers, gatherHeatPlayer{AccountID: p.AccountID, Username: p.Username, Team: p.Team})
			}
		}
		for _, e := range m.Events {
			vm.Events = append(vm.Events, gatherMapEventView{AccountID: e.AccountID, Team: accountTeam[e.AccountID], Kind: e.Kind, X: e.X, Y: e.Y, Fill: gatherEventColor(e.Kind)})
		}
		data.Maps = append(data.Maps, vm)
	}
	s.render(w, r, "gather", http.StatusOK, data)
}

type gathersPageData struct {
	Base
	Gathers  []store.GatherListEntry
	Total    int
	Page     int
	Pages    int
	PrevPage int
	NextPage int
}

func (s *Server) pageGathers(w http.ResponseWriter, r *http.Request) {
	page := 1
	if n, err := strconv.Atoi(strings.TrimSpace(r.URL.Query().Get("page"))); err == nil && n > 0 {
		page = n
	}
	list, err := s.store.GatherListPage(r.Context(), page, 25)
	if err != nil {
		s.log.Error("gather list", "err", err)
		http.Error(w, "could not read the gathers", http.StatusInternalServerError)
		return
	}
	data := gathersPageData{
		Base: s.baseFor(w, r, "Gathers — Soldat Reloaded",
			"Browse completed Soldat Reloaded gathers: scores, maps and players, with a link to each gather's stats and heatmaps."),
		Gathers: list.Entries,
		Total:   list.Total,
		Page:    list.Page,
		Pages:   list.Pages,
	}
	if list.Page > 1 {
		data.PrevPage = list.Page - 1
	}
	if list.Page < list.Pages {
		data.NextPage = list.Page + 1
	}
	s.render(w, r, "gathers", http.StatusOK, data)
}
