package web

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"

	"soldatreloaded/platform/internal/auth"
	"soldatreloaded/platform/internal/store"
)

type credentials struct {
	Username string `json:"username"`
	Password string `json:"password"`
}

type authResponse struct {
	Token     string        `json:"token"`
	ExpiresAt int64         `json:"expires_at"`
	Account   store.Account `json:"account"`
}

type leaderEntry struct {
	Account store.Account `json:"account"`
	Stats   store.Stats   `json:"stats"`
	Private bool          `json:"private,omitempty"`
}

type leaderboardResponse struct {
	Players []leaderEntry `json:"players"`
	Sort    string        `json:"sort"`
}

const (
	defaultLeaderboardLimit = 50
	maxLeaderboardLimit     = 200
)

// leaderboardLimit parses the ?limit= query parameter of the gather leaderboard: a missing,
// non-numeric or non-positive value uses the default of 50, and values above the cap are
// clamped to 200.
func leaderboardLimit(raw string) int {
	n, err := strconv.Atoi(strings.TrimSpace(raw))
	if err != nil || n <= 0 {
		return defaultLeaderboardLimit
	}
	if n > maxLeaderboardLimit {
		return maxLeaderboardLimit
	}
	return n
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func writeError(w http.ResponseWriter, status int, message string) {
	writeJSON(w, status, map[string]string{"error": message})
}

func decodeCredentials(w http.ResponseWriter, r *http.Request) (credentials, bool) {
	var c credentials
	r.Body = http.MaxBytesReader(w, r.Body, 16<<10)
	dec := json.NewDecoder(r.Body)
	dec.DisallowUnknownFields()
	if err := dec.Decode(&c); err != nil {
		writeError(w, http.StatusBadRequest, "send a JSON object with username and password")
		return c, false
	}
	if err := dec.Decode(&struct{}{}); !errors.Is(err, io.EOF) {
		writeError(w, http.StatusBadRequest, "send one JSON object")
		return c, false
	}
	c.Username = strings.TrimSpace(c.Username)
	return c, true
}

func (s *Server) apiRegister(w http.ResponseWriter, r *http.Request) {
	if !s.limiter.allow(s.clientIP(r), time.Now()) {
		writeError(w, http.StatusTooManyRequests, "too many attempts, try again later")
		return
	}
	c, ok := decodeCredentials(w, r)
	if !ok {
		return
	}
	if !auth.ValidUsername(c.Username) {
		writeError(w, http.StatusBadRequest, "username is 3 to 20 letters, digits, underscore, dot or hyphen")
		return
	}
	if err := auth.CheckPassword(c.Password); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	hash, err := auth.HashPassword(c.Password)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "could not create the account")
		return
	}
	now := time.Now().Unix()
	account, err := s.store.CreateAccount(r.Context(), c.Username, hash, now)
	if errors.Is(err, store.ErrUsernameTaken) {
		writeError(w, http.StatusConflict, "that username is taken")
		return
	}
	if err != nil {
		s.log.Error("create account", "err", err)
		writeError(w, http.StatusInternalServerError, "could not create the account")
		return
	}
	raw, expires, err := s.issueSession(r.Context(), r, account.ID)
	if err != nil {
		s.log.Error("create session", "err", err)
		writeError(w, http.StatusInternalServerError, "account made, but signing in failed")
		return
	}
	writeJSON(w, http.StatusCreated, authResponse{Token: raw, ExpiresAt: expires.Unix(), Account: account})
}

func (s *Server) apiLogin(w http.ResponseWriter, r *http.Request) {
	if !s.limiter.allow(s.clientIP(r), time.Now()) {
		writeError(w, http.StatusTooManyRequests, "too many attempts, try again later")
		return
	}
	c, ok := decodeCredentials(w, r)
	if !ok {
		return
	}
	id, hash, err := s.store.PasswordHash(r.Context(), c.Username)
	if err != nil {
		// Spend the same work as a real verification so a missing account doesn't answer
		// faster than a wrong password.
		auth.VerifyPassword(s.dummy, c.Password)
		writeError(w, http.StatusUnauthorized, "wrong username or password")
		return
	}
	if !auth.VerifyPassword(hash, c.Password) {
		writeError(w, http.StatusUnauthorized, "wrong username or password")
		return
	}
	account, err := s.store.AccountByID(r.Context(), id)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "could not read the account")
		return
	}
	_ = s.store.TouchAccount(r.Context(), id, time.Now().Unix())
	account.LastSeenAt = time.Now().Unix()
	raw, expires, err := s.issueSession(r.Context(), r, id)
	if err != nil {
		s.log.Error("create session", "err", err)
		writeError(w, http.StatusInternalServerError, "could not sign in")
		return
	}
	writeJSON(w, http.StatusOK, authResponse{Token: raw, ExpiresAt: expires.Unix(), Account: account})
}

func (s *Server) apiLogout(w http.ResponseWriter, r *http.Request) {
	header := r.Header.Get("Authorization")
	if strings.HasPrefix(header, "Bearer ") {
		raw := strings.TrimSpace(strings.TrimPrefix(header, "Bearer "))
		if raw != "" {
			_ = s.store.DeleteSession(r.Context(), auth.TokenHash(raw))
		}
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) apiMe(w http.ResponseWriter, r *http.Request) {
	a, err := s.bearerAccount(r)
	if err != nil {
		writeError(w, http.StatusUnauthorized, "sign in first")
		return
	}
	profile, err := s.store.ProfileByID(r.Context(), a.ID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "could not read the profile")
		return
	}
	writeJSON(w, http.StatusOK, profile)
}

func (s *Server) apiPlayer(w http.ResponseWriter, r *http.Request) {
	username := strings.TrimSpace(r.PathValue("username"))
	if !auth.ValidUsername(username) {
		writeError(w, http.StatusNotFound, "no such player")
		return
	}
	profile, err := s.store.ProfileByUsername(r.Context(), username)
	if errors.Is(err, store.ErrNotFound) {
		writeError(w, http.StatusNotFound, "no such player")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "could not read the profile")
		return
	}
	visible, err := s.profileVisible(r.Context(), s.viewerAccountID(r), profile.Account.ID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "could not check profile privacy")
		return
	}
	if !visible {
		writeJSON(w, http.StatusOK, store.Profile{
			Account: privateAccount(profile.Account, false),
			Private: true,
		})
		return
	}
	writeJSON(w, http.StatusOK, profile)
}

func (s *Server) apiLeaderboard(w http.ResponseWriter, r *http.Request) {
	query := r.URL.Query()
	sortKey := store.NormalizeGatherSort(query.Get("sort"))
	rated, err := s.store.GatherLeaderboardBy(r.Context(), leaderboardLimit(query.Get("limit")), sortKey)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "could not read the leaderboard")
		return
	}
	players, err := s.leaderEntries(r.Context(), s.viewerAccountID(r), rated, sortKey)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "could not check leaderboard privacy")
		return
	}
	writeJSON(w, http.StatusOK, leaderboardResponse{Players: players, Sort: sortKey})
}

func (s *Server) apiDeathmatch(w http.ResponseWriter, r *http.Request) {
	entries, err := s.store.DeathmatchLeaderboard(r.Context(), 50)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "could not read the deathmatch leaderboard")
		return
	}
	if err := s.protectDeathmatchEntries(r.Context(), s.viewerAccountID(r), entries); err != nil {
		writeError(w, http.StatusInternalServerError, "could not check leaderboard privacy")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"entries": entries})
}

func (s *Server) apiStats(w http.ResponseWriter, r *http.Request) {
	stats, err := s.store.OverallStats(r.Context())
	if err != nil {
		writeError(w, http.StatusInternalServerError, "could not read the stats")
		return
	}
	writeJSON(w, http.StatusOK, stats)
}

func (s *Server) apiSSM(w http.ResponseWriter, r *http.Request) {
	entries, err := s.store.SSMLeaderboard(r.Context(), 50)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "could not read the Super Soldat Mates leaderboard")
		return
	}
	if err := s.protectSSMEntries(r.Context(), s.viewerAccountID(r), entries); err != nil {
		writeError(w, http.StatusInternalServerError, "could not check leaderboard privacy")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"entries": entries})
}

// apiAccount accepts either an Authorization: Bearer token or the website's session
// cookie, so /api/social works for clients and for the signed-in website alike.
func (s *Server) apiAccount(r *http.Request) (*store.Account, error) {
	if strings.HasPrefix(r.Header.Get("Authorization"), "Bearer ") {
		return s.bearerAccount(r)
	}
	if a := s.webAccount(r); a != nil {
		return a, nil
	}
	return nil, errors.New("sign in first")
}

func (s *Server) apiSocial(w http.ResponseWriter, r *http.Request) {
	account, err := s.apiAccount(r)
	if err != nil {
		writeError(w, http.StatusUnauthorized, "sign in first")
		return
	}
	ctx := r.Context()
	details, err := s.store.ProfileDetailsFor(ctx, account.ID)
	if err != nil {
		s.log.Error("api social profile", "err", err)
		writeError(w, http.StatusInternalServerError, "could not read your profile")
		return
	}
	clan, err := s.store.ClanForAccount(ctx, account.ID)
	if err != nil {
		s.log.Error("api social clan", "err", err)
		writeError(w, http.StatusInternalServerError, "could not read your clan")
		return
	}
	friends, err := s.store.Friends(ctx, account.ID)
	if err != nil {
		s.log.Error("api social friends", "err", err)
		writeError(w, http.StatusInternalServerError, "could not read your friends")
		return
	}
	incoming, err := s.store.IncomingFriendRequests(ctx, account.ID)
	if err != nil {
		s.log.Error("api social incoming requests", "err", err)
		writeError(w, http.StatusInternalServerError, "could not read your friend requests")
		return
	}
	outgoing, err := s.store.OutgoingFriendRequests(ctx, account.ID)
	if err != nil {
		s.log.Error("api social outgoing requests", "err", err)
		writeError(w, http.StatusInternalServerError, "could not read your friend requests")
		return
	}
	if err := s.protectFriendRows(ctx, account.ID, friends); err != nil {
		s.log.Error("api social friend privacy", "err", err)
		writeError(w, http.StatusInternalServerError, "could not check friend privacy")
		return
	}
	if err := s.protectFriendRequests(ctx, account.ID, incoming); err != nil {
		s.log.Error("api social incoming request privacy", "err", err)
		writeError(w, http.StatusInternalServerError, "could not check friend privacy")
		return
	}
	if err := s.protectFriendRequests(ctx, account.ID, outgoing); err != nil {
		s.log.Error("api social outgoing request privacy", "err", err)
		writeError(w, http.StatusInternalServerError, "could not check friend privacy")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"account":           account,
		"profile":           details,
		"clan":              clan,
		"friends":           friends,
		"incoming_requests": incoming,
		"outgoing_requests": outgoing,
	})
}
