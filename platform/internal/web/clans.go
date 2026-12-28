package web

import (
	"errors"
	"fmt"
	"net/http"
	"strings"

	"soldatreloaded/platform/internal/store"
)

type clansData struct {
	Base
	Clans    []store.ClanStats
	Factions []store.FactionStats
}

func (s *Server) pageClans(w http.ResponseWriter, r *http.Request) {
	clans, err := s.store.ClanStats(r.Context())
	if err != nil {
		s.log.Error("clan stats", "err", err)
		http.Error(w, "could not read the clan stats", http.StatusInternalServerError)
		return
	}
	factions, err := s.store.FactionStats(r.Context())
	if err != nil {
		s.log.Error("faction stats", "err", err)
		http.Error(w, "could not read the faction stats", http.StatusInternalServerError)
		return
	}
	viewerID := s.viewerAccountID(r)
	for i := range factions {
		if err := s.protectMemberStats(r.Context(), viewerID, factions[i].TopMembers); err != nil {
			s.log.Error("faction member privacy", "err", err)
			http.Error(w, "could not check faction privacy", http.StatusInternalServerError)
			return
		}
	}
	s.render(w, r, "clans", http.StatusOK, clansData{
		Base:     s.baseFor(w, r, "Clans & factions — Soldat Reloaded", "Soldat Reloaded clans and factions with completed-gather records: members, average MMR, gather appearances, W–L, kills, deaths, K/D and captures."),
		Clans:    clans,
		Factions: factions,
	})
}

type clanData struct {
	Base
	Clan store.ClanStats
}

func (s *Server) pageClan(w http.ResponseWriter, r *http.Request) {
	tag := strings.TrimSpace(r.PathValue("tag"))
	clan, err := s.store.ClanStatsForTag(r.Context(), tag)
	if errors.Is(err, store.ErrNotFound) {
		s.notFound(w, r, "No clan with that tag exists.")
		return
	}
	if err != nil {
		s.log.Error("clan stats detail", "tag", tag, "err", err)
		http.Error(w, "could not read the clan stats", http.StatusInternalServerError)
		return
	}
	if err := s.protectMemberStats(r.Context(), s.viewerAccountID(r), clan.Roster); err != nil {
		s.log.Error("clan roster privacy", "tag", tag, "err", err)
		http.Error(w, "could not check clan privacy", http.StatusInternalServerError)
		return
	}
	s.render(w, r, "clan", http.StatusOK, clanData{
		Base: s.baseFor(w, r, fmt.Sprintf("[%s] %s — Soldat Reloaded", clan.Tag, clan.Name), fmt.Sprintf("Roster and completed-gather stats for [%s] %s in Soldat Reloaded.", clan.Tag, clan.Name)),
		Clan: clan,
	})
}

type factionsData struct {
	Base
	Factions []store.FactionStats
}

func (s *Server) pageFactions(w http.ResponseWriter, r *http.Request) {
	factions, err := s.store.FactionStats(r.Context())
	if err != nil {
		s.log.Error("faction stats", "err", err)
		http.Error(w, "could not read the faction stats", http.StatusInternalServerError)
		return
	}
	s.render(w, r, "factions", http.StatusOK, factionsData{
		Base:     s.baseFor(w, r, "Factions — Soldat Reloaded", "Communists and Fascists: members, clans, average MMR, gather appearances, W–L, kills, deaths, K/D and captures from completed Soldat Reloaded gathers."),
		Factions: factions,
	})
}
