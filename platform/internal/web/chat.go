package web

import (
	"crypto/subtle"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"

	"soldatreloaded/platform/internal/store"
)

// validAPICSRF checks the X-CSRF-Token header against the website's sr_csrf cookie. It is
// required only when /api/social/chat is called with the session cookie; Bearer-token
// clients are exempt.
func (s *Server) validAPICSRF(r *http.Request) bool {
	c, err := r.Cookie(csrfCookie)
	if err != nil || c.Value == "" {
		return false
	}
	sent := r.Header.Get("X-CSRF-Token")
	if sent == "" || len(sent) != len(c.Value) {
		return false
	}
	return subtle.ConstantTimeCompare([]byte(sent), []byte(c.Value)) == 1
}

// apiChatAccount authenticates a chat API request. For POSTs authenticated by the website
// session cookie it also enforces the CSRF token; a Bearer token needs no CSRF.
func (s *Server) apiChatAccount(w http.ResponseWriter, r *http.Request, requireCSRF bool) (*store.Account, bool) {
	if strings.HasPrefix(r.Header.Get("Authorization"), "Bearer ") {
		a, err := s.bearerAccount(r)
		if err != nil {
			writeError(w, http.StatusUnauthorized, "sign in first")
			return nil, false
		}
		return a, true
	}
	a := s.webAccount(r)
	if a == nil {
		writeError(w, http.StatusUnauthorized, "sign in first")
		return nil, false
	}
	if requireCSRF && !s.validAPICSRF(r) {
		writeError(w, http.StatusForbidden, "missing or invalid X-CSRF-Token")
		return nil, false
	}
	return a, true
}

func (s *Server) apiSocialChatGet(w http.ResponseWriter, r *http.Request) {
	account, err := s.apiAccount(r)
	if err != nil {
		writeError(w, http.StatusUnauthorized, "sign in first")
		return
	}
	query := r.URL.Query()
	var after int64
	if raw := strings.TrimSpace(query.Get("after")); raw != "" {
		v, err := strconv.ParseInt(raw, 10, 64)
		if err != nil || v < 0 {
			writeError(w, http.StatusBadRequest, "after must be a non-negative integer")
			return
		}
		after = v
	}
	limit := store.DefaultChatLimit
	if raw := strings.TrimSpace(query.Get("limit")); raw != "" {
		v, err := strconv.Atoi(raw)
		if err != nil {
			writeError(w, http.StatusBadRequest, "limit must be a positive integer")
			return
		}
		if v > 0 {
			limit = v
		}
	}
	messages, err := s.store.SocialChatMessages(r.Context(), account.ID, after, limit)
	if err != nil {
		s.log.Error("social chat read", "err", err)
		writeError(w, http.StatusInternalServerError, "could not read the chat")
		return
	}
	latest := after
	if len(messages) > 0 {
		latest = messages[len(messages)-1].ID
	}
	writeJSON(w, http.StatusOK, map[string]any{"messages": messages, "latest_id": latest})
}

type chatPostRequest struct {
	Channel string `json:"channel"`
	Text    string `json:"text"`
	To      string `json:"to"`
}

func (s *Server) apiSocialChatPost(w http.ResponseWriter, r *http.Request) {
	account, ok := s.apiChatAccount(w, r, true)
	if !ok {
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, 16<<10)
	dec := json.NewDecoder(r.Body)
	var req chatPostRequest
	if err := dec.Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "send a JSON object with channel and text")
		return
	}
	if err := dec.Decode(&struct{}{}); !errors.Is(err, io.EOF) {
		writeError(w, http.StatusBadRequest, "send one JSON object")
		return
	}
	message, err := s.store.SendSocialChat(r.Context(), account.ID, req.Channel, req.Text, req.To, time.Now().Unix())
	if err != nil {
		if status, text, known := chatError(err); known {
			writeError(w, status, text)
			return
		}
		s.log.Error("social chat send", "err", err)
		writeError(w, http.StatusInternalServerError, "could not send the message")
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{"message": message})
}

// chatError maps store chat errors to an HTTP status and a player-facing message.
func chatError(err error) (int, string, bool) {
	switch {
	case errors.Is(err, store.ErrInvalidChatChannel):
		return http.StatusBadRequest, "Channel must be faction, clan or dm.", true
	case errors.Is(err, store.ErrInvalidChatText):
		return http.StatusBadRequest, "Message must be 1 to 200 characters on one line.", true
	case errors.Is(err, store.ErrChatFactionRequired):
		return http.StatusBadRequest, "Choose a faction before using faction chat.", true
	case errors.Is(err, store.ErrChatClanRequired):
		return http.StatusBadRequest, "Join a clan before using clan chat.", true
	case errors.Is(err, store.ErrChatDMNoTarget):
		return http.StatusBadRequest, "A direct message needs a recipient username.", true
	case errors.Is(err, store.ErrChatDMSelf):
		return http.StatusBadRequest, "You cannot send a direct message to yourself.", true
	case errors.Is(err, store.ErrChatDMNotFriends):
		return http.StatusBadRequest, "You can only send a direct message to a friend.", true
	case errors.Is(err, store.ErrPlayerNotFound), errors.Is(err, store.ErrNotFound):
		return http.StatusBadRequest, "No player by that name.", true
	}
	return 0, "", false
}
