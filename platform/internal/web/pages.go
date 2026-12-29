package web

import (
	"errors"
	"net/http"
	"net/url"
	"strings"
	"time"

	"soldatreloaded/platform/internal/auth"
	"soldatreloaded/platform/internal/store"
)

type homeData struct {
	Base
	Overview store.Overview
	Leaders  []leaderEntry
	Recent   []store.GatherSummary
	Classic  []MapInfo
	PoolSize int
	Random   int
}

func (s *Server) pageHome(w http.ResponseWriter, r *http.Request) {
	overview, err := s.store.Overview(r.Context())
	if err != nil {
		s.log.Error("overview", "err", err)
		http.Error(w, "could not read the database", http.StatusInternalServerError)
		return
	}
	leaders, err := s.store.GatherLeaderboard(r.Context(), 5)
	if err != nil {
		s.log.Error("leaderboard", "err", err)
		http.Error(w, "could not read the database", http.StatusInternalServerError)
		return
	}
	leaderEntries, err := s.leaderEntries(r.Context(), s.viewerAccountID(r), leaders, store.GatherSortMMR)
	if err != nil {
		s.log.Error("home leaderboard privacy", "err", err)
		http.Error(w, "could not check leaderboard privacy", http.StatusInternalServerError)
		return
	}
	recent, _ := s.store.RecentGathers(r.Context(), 5)
	data := homeData{
		Base:     s.baseFor(w, r, "Soldat Reloaded — 3v3 gather matches", "Soldat Reloaded is a fast 2D capture-the-flag shooter. Queue for a 3v3, best-of-three gather, vote on the map with your team and climb the ladder."),
		Overview: overview,
		Leaders:  leaderEntries,
		Recent:   recent,
		Classic:  classicPool(),
		PoolSize: len(mapPool()),
		Random:   poolRandomCount,
	}
	s.render(w, r, "home", http.StatusOK, data)
}

type tutorialData struct {
	Base
	Classic  []MapInfo
	Rotating []MapInfo
}

func (s *Server) pageTutorial(w http.ResponseWriter, r *http.Request) {
	s.render(w, r, "tutorial", http.StatusOK, tutorialData{
		Base:     s.baseFor(w, r, "How to play — Soldat Reloaded", "How Soldat Reloaded gathers work: accounts, the 3v3 best-of-three format, map voting, CTF roles, movement, aiming, communication and the map pool."),
		Classic:  classicPool(),
		Rotating: rotatingPool(),
	})
}

type roadmapData struct {
	Base
}

func (s *Server) pageRoadmap(w http.ResponseWriter, r *http.Request) {
	s.render(w, r, "roadmap", http.StatusOK, roadmapData{
		Base: s.baseFor(w, r, "Roadmap — Soldat Reloaded", "Everything requested for Soldat Reloaded and where it stands: rope and shuriken in gathers, the honour system, the post-gather stats screen, clans and friends, new weapons, waiting-room modes and more."),
	})
}

type leaderboardData struct {
	Base
	ActiveTab  string
	Entries    []leaderEntry
	Deathmatch []store.DeathmatchEntry
	SSM        []store.SSMEntry
	// Sort is the canonical gather ordering: "mmr", "score" or "honour".
	Sort string
}

const (
	leaderboardTabCTF  = "ctf-gather"
	leaderboardTabDM   = "dm"
	leaderboardTabRun  = "run-mode"
	leaderboardTabRope = "rope-mode"
	leaderboardTabSSM  = "ssm"
)

// leaderboardTabForPath maps the leaderboard URLs to the tab they show.
func leaderboardTabForPath(path string) string {
	switch path {
	case "/leaderboard/dm":
		return leaderboardTabDM
	case "/leaderboard/ssm":
		return leaderboardTabSSM
	default:
		return leaderboardTabCTF
	}
}

func (s *Server) pageLeaderboard(w http.ResponseWriter, r *http.Request) {
	tab := leaderboardTabForPath(r.URL.Path)
	data := leaderboardData{ActiveTab: tab}
	switch tab {
	case leaderboardTabDM:
		deathmatch, err := s.store.DeathmatchLeaderboard(r.Context(), 50)
		if err != nil {
			s.log.Error("deathmatch leaderboard", "err", err)
			http.Error(w, "could not read the deathmatch leaderboard", http.StatusInternalServerError)
			return
		}
		if err := s.protectDeathmatchEntries(r.Context(), s.viewerAccountID(r), deathmatch); err != nil {
			s.log.Error("deathmatch leaderboard privacy", "err", err)
			http.Error(w, "could not check leaderboard privacy", http.StatusInternalServerError)
			return
		}
		data.Deathmatch = deathmatch
	case leaderboardTabSSM:
		ssm, err := s.store.SSMLeaderboard(r.Context(), 50)
		if err != nil {
			s.log.Error("Super Soldat Mates leaderboard", "err", err)
			http.Error(w, "could not read the Super Soldat Mates leaderboard", http.StatusInternalServerError)
			return
		}
		if err := s.protectSSMEntries(r.Context(), s.viewerAccountID(r), ssm); err != nil {
			s.log.Error("Super Soldat Mates leaderboard privacy", "err", err)
			http.Error(w, "could not check leaderboard privacy", http.StatusInternalServerError)
			return
		}
		data.SSM = ssm
	default:
		query := r.URL.Query()
		sortKey := store.NormalizeGatherSort(query.Get("sort"))
		rated, err := s.store.GatherLeaderboardBy(r.Context(), leaderboardLimit(query.Get("limit")), sortKey)
		if err != nil {
			s.log.Error("leaderboard", "err", err)
			http.Error(w, "could not read the leaderboard", http.StatusInternalServerError)
			return
		}
		entries, err := s.leaderEntries(r.Context(), s.viewerAccountID(r), rated, sortKey)
		if err != nil {
			s.log.Error("leaderboard privacy", "err", err)
			http.Error(w, "could not check leaderboard privacy", http.StatusInternalServerError)
			return
		}
		data.Entries = entries
		data.Sort = sortKey
	}
	title := "Leaderboard — Soldat Reloaded"
	description := "The Soldat Reloaded leaderboards: the gather ladder scored 1–10 from per-round damage and objective play, deathmatch, run-mode, rope-mode and Super Soldat Mates rankings."
	switch tab {
	case leaderboardTabDM:
		title = "Deathmatch leaderboard — Soldat Reloaded"
		description = "The Soldat Reloaded deathmatch leaderboard: free-for-all TrueSkill MMR, wins, rounds, kills, deaths and win rate, separate from gather MMR."
	case leaderboardTabSSM:
		title = "Super Soldat Mates leaderboard — Soldat Reloaded"
		description = "The Soldat Reloaded Super Soldat Mates leaderboard: free-for-all TrueSkill MMR, wins, rounds, kills, deaths and win rate, separate from gather and deathmatch MMR."
	}
	data.Base = s.baseFor(w, r, title, description)
	s.render(w, r, "leaderboard", http.StatusOK, data)
}

func (s *Server) pageLeaderboardExpanded(w http.ResponseWriter, r *http.Request) {
	rated, err := s.store.GatherLeaderboard(r.Context(), 200)
	if err != nil {
		s.log.Error("expanded leaderboard", "err", err)
		http.Error(w, "could not read the leaderboard", http.StatusInternalServerError)
		return
	}
	entries, err := s.leaderEntries(r.Context(), s.viewerAccountID(r), rated, store.GatherSortMMR)
	if err != nil {
		s.log.Error("expanded leaderboard privacy", "err", err)
		http.Error(w, "could not check leaderboard privacy", http.StatusInternalServerError)
		return
	}
	s.render(w, r, "leaderboard_expanded", http.StatusOK, leaderboardData{
		Base:    s.baseFor(w, r, "Expanded stats — Soldat Reloaded", "Every gather player's full stat line: soldat-stats-web score and lanes, MMR, record, and per-round kills, deaths, assists, damage, flags and accuracy."),
		Entries: entries,
	})
}

type playerData struct {
	Base
	Profile store.Profile
	Private bool
}

type statsData struct {
	Base
	Stats store.OverallStats
}

func (s *Server) pageStats(w http.ResponseWriter, r *http.Request) {
	stats, err := s.store.OverallStats(r.Context())
	if err != nil {
		s.log.Error("overall stats", "err", err)
		http.Error(w, "could not read the stats", http.StatusInternalServerError)
		return
	}
	s.render(w, r, "stats", http.StatusOK, statsData{
		Base:  s.baseFor(w, r, "Stats — Soldat Reloaded", "Weapon and map statistics across all completed gathers and deathmatch rounds, with player profiles linked to their own records."),
		Stats: stats,
	})
}

func (s *Server) pagePlayer(w http.ResponseWriter, r *http.Request) {
	username := strings.TrimSpace(r.PathValue("username"))
	if !auth.ValidUsername(username) {
		s.notFound(w, r, "No player by that name has played a gather yet.")
		return
	}
	profile, err := s.store.ProfileByUsername(r.Context(), username)
	if errors.Is(err, store.ErrNotFound) {
		s.notFound(w, r, "No player by that name has played a gather yet.")
		return
	}
	if err != nil {
		s.log.Error("profile", "err", err)
		http.Error(w, "could not read the profile", http.StatusInternalServerError)
		return
	}
	visible, err := s.profileVisible(r.Context(), s.viewerAccountID(r), profile.Account.ID)
	if err != nil {
		s.log.Error("profile privacy", "err", err)
		http.Error(w, "could not check profile privacy", http.StatusInternalServerError)
		return
	}
	if !visible {
		profile = store.Profile{
			Account: privateAccount(profile.Account, false),
			Private: true,
		}
		s.render(w, r, "player", http.StatusOK, playerData{
			Base:    s.baseFor(w, r, profile.Account.Username+" — Soldat Reloaded", "This profile is private."),
			Profile: profile,
			Private: true,
		})
		return
	}
	s.render(w, r, "player", http.StatusOK, playerData{
		Base:    s.baseFor(w, r, profile.Account.Username+" — Soldat Reloaded", "Gather record, MMR and ratios for "+profile.Account.Username+"."),
		Profile: profile,
	})
}

type downloadsData struct {
	Base
	ArchiveLinux   string
	ArchiveWindows string
	ReleasesURL    string
	Launcher       string
}

func (s *Server) pageDownloads(w http.ResponseWriter, r *http.Request) {
	base := "https://github.com/" + s.cfg.GitHubRepository + "/releases/latest/download/"
	s.render(w, r, "downloads", http.StatusOK, downloadsData{
		Base:           s.baseFor(w, r, "Download — Soldat Reloaded", "Download the latest Soldat Reloaded client for Windows or Linux. It ships the account and gather screens and updates itself."),
		ArchiveLinux:   base + "soldatreloaded-linux.zip",
		ArchiveWindows: base + "soldatreloaded-windows.zip",
		ReleasesURL:    "https://github.com/" + s.cfg.GitHubRepository + "/releases",
		Launcher:       base + "soldatreloaded-launcher",
	})
}

type serversData struct {
	Base
}

func (s *Server) pageServers(w http.ResponseWriter, r *http.Request) {
	s.render(w, r, "servers", http.StatusOK, serversData{
		Base: s.baseFor(w, r, "Servers — Soldat Reloaded", "Public Soldat Reloaded servers. Guests can play here; gather matches need an account."),
	})
}

type authPageData struct {
	Base
	Error string
	Next  string
	Mode  string
}

func (s *Server) renderAuth(w http.ResponseWriter, r *http.Request, mode, next, message string, status int) {
	title := "Sign in"
	desc := "Sign in to your Soldat Reloaded account to see your stats and join gathers."
	if mode == "register" {
		title = "Create account"
		desc = "Create a free Soldat Reloaded account to play gathers and track your stats."
	}
	s.render(w, r, mode, status, authPageData{
		Base:  s.baseFor(w, r, title+" — Soldat Reloaded", desc),
		Error: message,
		Next:  next,
		Mode:  mode,
	})
}

func (s *Server) pageLogin(w http.ResponseWriter, r *http.Request) {
	s.renderAuth(w, r, "login", safeNext(r.URL.Query().Get("next")), "", http.StatusOK)
}

func (s *Server) pageRegister(w http.ResponseWriter, r *http.Request) {
	s.renderAuth(w, r, "register", safeNext(r.URL.Query().Get("next")), "", http.StatusOK)
}

func (s *Server) loginPost(w http.ResponseWriter, r *http.Request) {
	if !s.validCSRF(r) {
		s.renderAuth(w, r, "login", "", "That form expired. Please try again.", http.StatusBadRequest)
		return
	}
	if !s.limiter.allow(s.clientIP(r), time.Now()) {
		s.renderAuth(w, r, "login", "", "Too many attempts. Try again in a few minutes.", http.StatusTooManyRequests)
		return
	}
	username := strings.TrimSpace(r.PostForm.Get("username"))
	password := r.PostForm.Get("password")
	next := safeNext(r.PostForm.Get("next"))
	id, hash, err := s.store.PasswordHash(r.Context(), username)
	if err != nil || !auth.VerifyPassword(hash, password) {
		if err != nil {
			auth.VerifyPassword(s.dummy, password)
		}
		s.renderAuth(w, r, "login", next, "Wrong username or password.", http.StatusUnauthorized)
		return
	}
	raw, expires, err := s.issueSession(r.Context(), r, id)
	if err != nil {
		s.log.Error("create session", "err", err)
		s.renderAuth(w, r, "login", next, "Could not sign in right now. Try again.", http.StatusInternalServerError)
		return
	}
	_ = s.store.TouchAccount(r.Context(), id, time.Now().Unix())
	s.setSessionCookie(w, r, raw, expires)
	if next != "" {
		http.Redirect(w, r, next, http.StatusSeeOther)
		return
	}
	a, err := s.store.AccountByID(r.Context(), id)
	if err != nil {
		http.Redirect(w, r, "/", http.StatusSeeOther)
		return
	}
	http.Redirect(w, r, "/player/"+url.PathEscape(a.Username), http.StatusSeeOther)
}

func (s *Server) registerPost(w http.ResponseWriter, r *http.Request) {
	if !s.validCSRF(r) {
		s.renderAuth(w, r, "register", "", "That form expired. Please try again.", http.StatusBadRequest)
		return
	}
	if !s.limiter.allow(s.clientIP(r), time.Now()) {
		s.renderAuth(w, r, "register", "", "Too many attempts. Try again in a few minutes.", http.StatusTooManyRequests)
		return
	}
	username := strings.TrimSpace(r.PostForm.Get("username"))
	password := r.PostForm.Get("password")
	confirm := r.PostForm.Get("confirm")
	next := safeNext(r.PostForm.Get("next"))
	switch {
	case !auth.ValidUsername(username):
		s.renderAuth(w, r, "register", next, "Username: 3 to 20 letters, digits, underscore, dot or hyphen.", http.StatusBadRequest)
		return
	case password != confirm:
		s.renderAuth(w, r, "register", next, "The two passwords do not match.", http.StatusBadRequest)
		return
	case auth.CheckPassword(password) != nil:
		s.renderAuth(w, r, "register", next, "Password: at least 8 and at most 72 characters.", http.StatusBadRequest)
		return
	}
	hash, err := auth.HashPassword(password)
	if err != nil {
		s.renderAuth(w, r, "register", next, "Could not create the account. Try again.", http.StatusInternalServerError)
		return
	}
	account, err := s.store.CreateAccount(r.Context(), username, hash, time.Now().Unix())
	if errors.Is(err, store.ErrUsernameTaken) {
		s.renderAuth(w, r, "register", next, "That username is taken.", http.StatusConflict)
		return
	}
	if err != nil {
		s.log.Error("create account", "err", err)
		s.renderAuth(w, r, "register", next, "Could not create the account. Try again.", http.StatusInternalServerError)
		return
	}
	raw, expires, err := s.issueSession(r.Context(), r, account.ID)
	if err != nil {
		s.log.Error("create session", "err", err)
		s.renderAuth(w, r, "register", next, "Account made, but signing in failed. Sign in instead.", http.StatusInternalServerError)
		return
	}
	s.setSessionCookie(w, r, raw, expires)
	if next != "" {
		http.Redirect(w, r, next, http.StatusSeeOther)
		return
	}
	http.Redirect(w, r, "/player/"+url.PathEscape(account.Username), http.StatusSeeOther)
}

func (s *Server) logoutPost(w http.ResponseWriter, r *http.Request) {
	if !s.validCSRF(r) {
		http.Error(w, "form expired", http.StatusBadRequest)
		return
	}
	if c, err := r.Cookie(sessionCookie); err == nil && c.Value != "" {
		_ = s.store.DeleteSession(r.Context(), auth.TokenHash(c.Value))
	}
	s.clearSessionCookie(w, r)
	http.Redirect(w, r, "/", http.StatusSeeOther)
}

func safeNext(next string) string {
	if next == "" || !strings.HasPrefix(next, "/") || strings.HasPrefix(next, "//") || strings.ContainsAny(next, "\\\r\n") {
		return ""
	}
	return next
}
