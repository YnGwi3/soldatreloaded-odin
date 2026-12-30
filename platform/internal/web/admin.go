package web

import (
	"crypto/sha256"
	"errors"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"soldatreloaded/platform/internal/auth"
	"soldatreloaded/platform/internal/store"
)

const adminCookie = "sr_admin"

type adminLoginData struct {
	CSRF  string
	Error string
}

type adminPageData struct {
	CSRF         string
	Notice       string
	Error        string
	Gathers      []store.AdminGather
	Accounts     []store.Account
	AccountTotal int
	Query        string
}

var adminNotices = map[string]string{
	"gather_deleted":   "Gather deleted. Surviving TrueSkill ratings, per-match MMRs, stats and honours now follow the remaining gathers.",
	"account_banned":   "Account banned from playing. Running game servers kick it within a couple of seconds.",
	"account_unbanned": "Account unbanned. It can play again.",
}

var adminErrors = map[string]string{
	"csrf":            "That form expired. Please try again.",
	"gather_missing":  "That gather no longer exists.",
	"gather_live":     "A live gather cannot be deleted while the game server is running it.",
	"gather_active":   "A live gather is running. Wait for it to finish before deleting a completed gather so the ratings stay consistent.",
	"gather_legacy":   "That gather predates TrueSkill, so its removal cannot be recalculated safely. Nothing was deleted.",
	"rating_history":  "The TrueSkill history could not be reconstructed, so nothing was deleted.",
	"account_missing": "That account no longer exists.",
	"bad_id":          "That request was not valid.",
	"server":          "Something went wrong. Check the server log.",
}

func (s *Server) adminEnabled() bool {
	return s.cfg.AdminPasswordHash != ""
}

func (s *Server) adminNoIndex(w http.ResponseWriter) {
	w.Header().Set("X-Robots-Tag", "noindex, nofollow")
}

// adminPasswordTag binds an admin session to the currently configured password hash.
// Changing the env hash invalidates every older session at its next check.
func (s *Server) adminPasswordTag() []byte {
	sum := sha256.Sum256([]byte(s.cfg.AdminPasswordHash))
	return sum[:]
}

func (s *Server) adminAuthed(r *http.Request) bool {
	if !s.adminEnabled() {
		return false
	}
	c, err := r.Cookie(adminCookie)
	if err != nil || c.Value == "" {
		return false
	}
	ok, err := s.store.AdminSessionValid(r.Context(), auth.TokenHash(c.Value), s.adminPasswordTag(), time.Now().Unix())
	if err != nil {
		s.log.Error("check admin session", "err", err)
		return false
	}
	return ok
}

func (s *Server) requireAdmin(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if !s.adminEnabled() {
			http.NotFound(w, r)
			return
		}
		s.adminNoIndex(w)
		if !s.adminAuthed(r) {
			http.Redirect(w, r, "/admin/login", http.StatusSeeOther)
			return
		}
		next(w, r)
	}
}

func (s *Server) setAdminCookie(w http.ResponseWriter, r *http.Request, raw string, expires time.Time) {
	http.SetCookie(w, &http.Cookie{
		Name:     adminCookie,
		Value:    raw,
		Path:     "/admin",
		Expires:  expires,
		MaxAge:   int(time.Until(expires).Seconds()),
		HttpOnly: true,
		Secure:   s.secureRequest(r),
		SameSite: http.SameSiteStrictMode,
	})
}

func (s *Server) clearAdminCookie(w http.ResponseWriter, r *http.Request) {
	http.SetCookie(w, &http.Cookie{
		Name:     adminCookie,
		Value:    "",
		Path:     "/admin",
		Expires:  time.Unix(0, 0),
		MaxAge:   -1,
		HttpOnly: true,
		Secure:   s.secureRequest(r),
		SameSite: http.SameSiteStrictMode,
	})
}

func (s *Server) renderAdminLogin(w http.ResponseWriter, r *http.Request, message string, status int) {
	s.render(w, r, "admin_login", status, adminLoginData{
		CSRF:  s.csrfToken(w, r),
		Error: message,
	})
}

func (s *Server) adminLoginPage(w http.ResponseWriter, r *http.Request) {
	if !s.adminEnabled() {
		http.NotFound(w, r)
		return
	}
	s.adminNoIndex(w)
	if s.adminAuthed(r) {
		http.Redirect(w, r, "/admin", http.StatusSeeOther)
		return
	}
	s.renderAdminLogin(w, r, "", http.StatusOK)
}

func (s *Server) adminLoginPost(w http.ResponseWriter, r *http.Request) {
	if !s.adminEnabled() {
		http.NotFound(w, r)
		return
	}
	s.adminNoIndex(w)
	if !s.validCSRF(r) {
		s.renderAdminLogin(w, r, "That form expired. Please try again.", http.StatusBadRequest)
		return
	}
	if !s.adminLimiter.allow(s.clientIP(r), time.Now()) {
		s.renderAdminLogin(w, r, "Too many attempts. Try again in a few minutes.", http.StatusTooManyRequests)
		return
	}
	password := r.PostForm.Get("password")
	if password == "" || len(password) > 1024 || !auth.VerifyPassword(s.cfg.AdminPasswordHash, password) {
		s.renderAdminLogin(w, r, "Wrong password.", http.StatusUnauthorized)
		return
	}
	raw, tokenHash, err := auth.NewToken()
	if err != nil {
		s.log.Error("make admin session token", "err", err)
		s.renderAdminLogin(w, r, "Could not sign in right now. Try again.", http.StatusInternalServerError)
		return
	}
	now := time.Now()
	expires := now.Add(s.cfg.AdminSessionTTL)
	if err := s.store.CreateAdminSession(r.Context(), tokenHash, s.adminPasswordTag(), now.Unix(), expires.Unix(), truncate(r.UserAgent(), 200)); err != nil {
		s.log.Error("create admin session", "err", err)
		s.renderAdminLogin(w, r, "Could not sign in right now. Try again.", http.StatusInternalServerError)
		return
	}
	_ = s.store.PurgeExpiredAdminSessions(r.Context(), now.Unix())
	s.setAdminCookie(w, r, raw, expires)
	s.log.Info("admin signed in", "ip", s.clientIP(r))
	http.Redirect(w, r, "/admin", http.StatusSeeOther)
}

func (s *Server) adminLogout(w http.ResponseWriter, r *http.Request) {
	if !s.validCSRF(r) {
		http.Error(w, "form expired", http.StatusBadRequest)
		return
	}
	if c, err := r.Cookie(adminCookie); err == nil && c.Value != "" {
		if err := s.store.DeleteAdminSession(r.Context(), auth.TokenHash(c.Value)); err != nil {
			s.log.Error("delete admin session", "err", err)
		}
	}
	s.clearAdminCookie(w, r)
	http.Redirect(w, r, "/admin/login", http.StatusSeeOther)
}

func (s *Server) adminPage(w http.ResponseWriter, r *http.Request) {
	query := strings.TrimSpace(r.URL.Query().Get("q"))
	if len(query) > 80 {
		query = query[:80]
	}
	gathers, err := s.store.AdminGathers(r.Context(), 100)
	if err != nil {
		s.log.Error("admin gathers", "err", err)
		http.Error(w, "could not read gathers", http.StatusInternalServerError)
		return
	}
	accounts, total, err := s.store.AdminAccounts(r.Context(), query, 200)
	if err != nil {
		s.log.Error("admin accounts", "err", err)
		http.Error(w, "could not read accounts", http.StatusInternalServerError)
		return
	}
	notice := adminNotices[r.URL.Query().Get("notice")]
	errMsg := adminErrors[r.URL.Query().Get("error")]
	s.render(w, r, "admin", http.StatusOK, adminPageData{
		CSRF:         s.csrfToken(w, r),
		Notice:       notice,
		Error:        errMsg,
		Gathers:      gathers,
		Accounts:     accounts,
		AccountTotal: total,
		Query:        query,
	})
}

func adminRedirect(w http.ResponseWriter, r *http.Request, notice, errCode, query string) {
	q := url.Values{}
	if notice != "" {
		q.Set("notice", notice)
	}
	if errCode != "" {
		q.Set("error", errCode)
	}
	if query = strings.TrimSpace(query); query != "" {
		q.Set("q", query)
	}
	dest := "/admin"
	if encoded := q.Encode(); encoded != "" {
		dest += "?" + encoded
	}
	http.Redirect(w, r, dest, http.StatusSeeOther)
}

func (s *Server) adminGatherDelete(w http.ResponseWriter, r *http.Request) {
	if !s.validCSRF(r) {
		adminRedirect(w, r, "", "csrf", "")
		return
	}
	id, err := strconv.ParseInt(r.PathValue("id"), 10, 64)
	if err != nil || id <= 0 {
		adminRedirect(w, r, "", "bad_id", "")
		return
	}
	err = s.store.DeleteGather(r.Context(), id)
	switch {
	case errors.Is(err, store.ErrNotFound):
		adminRedirect(w, r, "", "gather_missing", "")
	case errors.Is(err, store.ErrGatherLive):
		adminRedirect(w, r, "", "gather_live", "")
	case errors.Is(err, store.ErrGatherActive):
		adminRedirect(w, r, "", "gather_active", "")
	case errors.Is(err, store.ErrGatherLegacy):
		adminRedirect(w, r, "", "gather_legacy", "")
	case errors.Is(err, store.ErrRatingHistory):
		adminRedirect(w, r, "", "rating_history", "")
	case err != nil:
		s.log.Error("admin delete gather", "id", id, "err", err)
		adminRedirect(w, r, "", "server", "")
	default:
		s.log.Info("admin deleted gather", "id", id, "ip", s.clientIP(r))
		adminRedirect(w, r, "gather_deleted", "", "")
	}
}

func sanitizeBanReason(reason string) string {
	reason = strings.Map(func(r rune) rune {
		if r < 32 || r == 127 {
			return ' '
		}
		return r
	}, reason)
	reason = strings.Join(strings.Fields(reason), " ")
	if utf8.RuneCountInString(reason) > 200 {
		reason = string([]rune(reason)[:200])
	}
	reason = strings.TrimSpace(reason)
	if reason == "" {
		return "Banned by an admin"
	}
	return reason
}

func (s *Server) adminAccountBan(w http.ResponseWriter, r *http.Request) {
	if !s.validCSRF(r) {
		adminRedirect(w, r, "", "csrf", "")
		return
	}
	id, err := strconv.ParseInt(r.PathValue("id"), 10, 64)
	if err != nil || id <= 0 {
		adminRedirect(w, r, "", "bad_id", "")
		return
	}
	query := r.PostForm.Get("q")
	reason := sanitizeBanReason(r.PostForm.Get("reason"))
	err = s.store.SetAccountBan(r.Context(), id, true, reason, time.Now().Unix())
	switch {
	case errors.Is(err, store.ErrNotFound):
		adminRedirect(w, r, "", "account_missing", query)
	case err != nil:
		s.log.Error("admin ban account", "id", id, "err", err)
		adminRedirect(w, r, "", "server", query)
	default:
		s.log.Info("admin banned account", "account", id, "ip", s.clientIP(r), "reason", reason)
		adminRedirect(w, r, "account_banned", "", query)
	}
}

func (s *Server) adminAccountUnban(w http.ResponseWriter, r *http.Request) {
	if !s.validCSRF(r) {
		adminRedirect(w, r, "", "csrf", "")
		return
	}
	id, err := strconv.ParseInt(r.PathValue("id"), 10, 64)
	if err != nil || id <= 0 {
		adminRedirect(w, r, "", "bad_id", "")
		return
	}
	query := r.PostForm.Get("q")
	err = s.store.SetAccountBan(r.Context(), id, false, "", time.Now().Unix())
	switch {
	case errors.Is(err, store.ErrNotFound):
		adminRedirect(w, r, "", "account_missing", query)
	case err != nil:
		s.log.Error("admin unban account", "id", id, "err", err)
		adminRedirect(w, r, "", "server", query)
	default:
		s.log.Info("admin unbanned account", "account", id, "ip", s.clientIP(r))
		adminRedirect(w, r, "account_unbanned", "", query)
	}
}
