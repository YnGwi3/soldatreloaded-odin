package web

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"embed"
	"encoding/base64"
	"errors"
	"fmt"
	"html/template"
	"io/fs"
	"log/slog"
	"math"
	"net"
	"net/http"
	"strings"
	"time"

	"soldatreloaded/platform/internal/auth"
	"soldatreloaded/platform/internal/store"
)

//go:embed templates/*.html
var templateFiles embed.FS

//go:embed static
var staticFiles embed.FS

var pageNames = []string{
	"home", "news", "clips", "guide", "tutorial", "leaderboard", "leaderboard_expanded", "run_leaderboard", "clans", "clan", "player", "stats", "gather", "gathers", "social", "settings", "downloads", "login", "register", "notfound",
	"admin_login", "admin",
}

type Server struct {
	cfg          Config
	store        *store.Store
	log          *slog.Logger
	pages        map[string]*template.Template
	mux          *http.ServeMux
	limiter      *authLimiter
	adminLimiter *authLimiter
	lobby        *lobbyRegistry
	dummy        string // a hash verified for unknown usernames, so a miss costs a login
}

func New(cfg Config, st *store.Store, log *slog.Logger) (*Server, error) {
	if log == nil {
		log = slog.Default()
	}
	if cfg.SessionTTL <= 0 {
		cfg.SessionTTL = 30 * 24 * time.Hour
	}
	if cfg.AdminSessionTTL <= 0 {
		cfg.AdminSessionTTL = 12 * time.Hour
	}
	if cfg.LobbyTTL <= 0 {
		cfg.LobbyTTL = 95 * time.Second
	}
	if cfg.LobbyHeartbeat <= 0 {
		cfg.LobbyHeartbeat = 30 * time.Second
	}
	if cfg.LobbyMaxPerIP <= 0 {
		cfg.LobbyMaxPerIP = 16
	}
	s := &Server{
		cfg:          cfg,
		store:        st,
		log:          log,
		pages:        map[string]*template.Template{},
		mux:          http.NewServeMux(),
		limiter:      newAuthLimiter(24, 15*time.Minute),
		adminLimiter: newAuthLimiter(10, 15*time.Minute),
		lobby:        newLobbyRegistry(cfg.LobbyTTL, cfg.LobbyMaxPerIP),
	}
	dummy, err := auth.HashPassword("a dummy password used only for timing")
	if err != nil {
		return nil, err
	}
	s.dummy = dummy
	funcs := template.FuncMap{
		"date":     formatDate,
		"datetime": formatDateTime,
		"pct":      formatPercent,
		"ratio":    formatRatio,
		"one":      func(v float64) string { return fmt.Sprintf("%.1f", v) },
		"whole":    func(v float64) string { return fmt.Sprintf("%.0f", v) },
		"k": func(v any) string {
			switch n := v.(type) {
			case int:
				return formatDamage(float64(n))
			case int64:
				return formatDamage(float64(n))
			case float32:
				return formatDamage(float64(n))
			case float64:
				return formatDamage(n)
			}
			return ""
		},
		"avg": func(v float64) string {
			if math.Abs(v-math.Round(v)) < 0.05 {
				return fmt.Sprintf("%.0f", v)
			}
			return fmt.Sprintf("%.1f", v)
		},
		"per": func(v, n int) float64 {
			if n <= 0 {
				return 0
			}
			return float64(v) / float64(n)
		},
		"perf": func(v float64, n int) float64 {
			if n <= 0 {
				return 0
			}
			return v / float64(n)
		},
		"mapLabel":     mapLabel,
		"mapName":      mapDisplayName,
		"team":         teamLabel,
		"initial":      initial,
		"add":          func(a, b int) int { return a + b },
		"seq":          seq,
		"runTime":      runTimeText,
		"summarizeRun": summarizeRun,
		"mapPool":      mapPool,
		"outcome":      outcome,
		"outcomeClass": outcomeClass,
		"faction":      factionLabel,
		"clanRole":     clanRoleLabel,
		"hasPrefix":    strings.HasPrefix,
		"serverName":   func() string { return "Soldat Reloaded" },
	}
	for _, name := range pageNames {
		t, err := template.New(name).Funcs(funcs).ParseFS(templateFiles, "templates/partials.html", "templates/"+name+".html")
		if err != nil {
			return nil, fmt.Errorf("parse template %s: %w", name, err)
		}
		s.pages[name] = t
	}
	staticFS, err := fs.Sub(staticFiles, "static")
	if err != nil {
		return nil, err
	}
	staticHandler := http.StripPrefix("/static/", http.FileServer(http.FS(staticFS)))
	s.routes(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-cache")
		staticHandler.ServeHTTP(w, r)
	}))
	if err := st.PurgeExpiredSessions(context.Background(), time.Now().Unix()); err != nil {
		log.Warn("purge sessions", "err", err)
	}
	if err := st.PurgeExpiredAdminSessions(context.Background(), time.Now().Unix()); err != nil {
		log.Warn("purge admin sessions", "err", err)
	}
	return s, nil
}

func (s *Server) Handler() http.Handler {
	return s.security(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		s.mux.ServeHTTP(w, r)
	}))
}

func redirectTo(target string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, target, http.StatusMovedPermanently)
	}
}

// redirectToPreservingQuery redirects to target and keeps the request's query string, so
// old /leaderboard/run?map=... links still open the same map on /leaderboard/run-mode.
func redirectToPreservingQuery(target string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		dest := target
		if r.URL.RawQuery != "" {
			dest += "?" + r.URL.RawQuery
		}
		http.Redirect(w, r, dest, http.StatusMovedPermanently)
	}
}

func (s *Server) routes(static http.Handler) {
	s.mux.Handle("GET /static/", static)

	s.mux.HandleFunc("GET /{$}", s.pageHome)
	s.mux.HandleFunc("GET /news", s.pageNews)
	s.mux.HandleFunc("POST /news", s.newsPost)
	s.mux.HandleFunc("POST /news/{id}/delete", s.newsDeletePost)
	s.mux.HandleFunc("GET /clips", s.pageClips)
	s.mux.HandleFunc("POST /clips/{id}/report", s.clipsReportPost)
	s.mux.HandleFunc("POST /clips/{id}/delete", s.clipsDeletePost)
	s.mux.HandleFunc("GET /guide", s.pageGuide)
	s.mux.HandleFunc("GET /tutorial", s.pageTutorial)
	s.mux.HandleFunc("GET /leaderboard", s.pageLeaderboard)
	s.mux.HandleFunc("GET /leaderboard/ctf-gather", s.pageLeaderboard)
	s.mux.HandleFunc("GET /leaderboard/dm", s.pageLeaderboard)
	s.mux.HandleFunc("GET /leaderboard/run-mode", s.pageRunLeaderboard)
	s.mux.HandleFunc("GET /leaderboard/rope-mode", s.pageRunLeaderboard)
	s.mux.HandleFunc("GET /leaderboard/ssm", s.pageLeaderboard)
	s.mux.HandleFunc("GET /leaderboard/expanded", s.pageLeaderboardExpanded)
	s.mux.HandleFunc("GET /leaderboard/run", redirectToPreservingQuery("/leaderboard/run-mode"))
	s.mux.HandleFunc("GET /leaderboard/rope", redirectToPreservingQuery("/leaderboard/rope-mode"))
	s.mux.HandleFunc("GET /gathers", s.pageGathers)
	s.mux.HandleFunc("GET /gather/{id}", s.pageGather)
	s.mux.HandleFunc("GET /stats", s.pageStats)
	s.mux.HandleFunc("GET /ssm", redirectTo("/leaderboard/ssm"))
	s.mux.HandleFunc("GET /super-soldat-mates", redirectTo("/leaderboard/ssm"))
	s.mux.HandleFunc("GET /clans", s.pageClans)
	s.mux.HandleFunc("GET /clans/{tag}", s.pageClan)
	s.mux.HandleFunc("GET /factions", redirectTo("/clans#factions"))
	s.mux.HandleFunc("GET /roadmap", redirectTo("/"))
	s.mux.HandleFunc("GET /player/{username}", s.pagePlayer)
	s.mux.HandleFunc("GET /avatars/{username}", s.pageAvatar)
	s.mux.HandleFunc("GET /social", s.pageSocial)
	s.mux.HandleFunc("GET /settings/profile", s.pageSettingsProfile)
	s.mux.HandleFunc("POST /settings/profile", s.settingsProfilePost)
	s.mux.HandleFunc("POST /social/clan/create", s.socialClanCreate)
	s.mux.HandleFunc("POST /social/clan/join", s.socialClanJoin)
	s.mux.HandleFunc("POST /social/clan/leave", s.socialClanLeave)
	s.mux.HandleFunc("POST /social/clan/disband", s.socialClanDisband)
	s.mux.HandleFunc("POST /social/friends/add", s.socialFriendAdd)
	s.mux.HandleFunc("POST /social/friends/accept", s.socialFriendAccept)
	s.mux.HandleFunc("POST /social/friends/decline", s.socialFriendDecline)
	s.mux.HandleFunc("POST /social/friends/remove", s.socialFriendRemove)
	s.mux.HandleFunc("POST /social/friends/cancel", s.socialFriendCancel)
	s.mux.HandleFunc("GET /downloads", s.pageDownloads)
	s.mux.HandleFunc("GET /servers", redirectTo("/tutorial#setup"))
	s.mux.HandleFunc("GET /login", s.pageLogin)
	s.mux.HandleFunc("POST /login", s.loginPost)
	s.mux.HandleFunc("GET /register", s.pageRegister)
	s.mux.HandleFunc("POST /register", s.registerPost)
	s.mux.HandleFunc("POST /logout", s.logoutPost)
	s.mux.HandleFunc("GET /admin/login", s.adminLoginPage)
	s.mux.HandleFunc("POST /admin/login", s.adminLoginPost)
	s.mux.HandleFunc("GET /admin", s.requireAdmin(s.adminPage))
	s.mux.HandleFunc("POST /admin/logout", s.requireAdmin(s.adminLogout))
	s.mux.HandleFunc("POST /admin/gathers/{id}/delete", s.requireAdmin(s.adminGatherDelete))
	s.mux.HandleFunc("POST /admin/accounts/{id}/ban", s.requireAdmin(s.adminAccountBan))
	s.mux.HandleFunc("POST /admin/accounts/{id}/unban", s.requireAdmin(s.adminAccountUnban))
	s.mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		_, _ = w.Write([]byte("ok\n"))
	})

	// The client's JSON API. Tokens are Bearer tokens; the website uses cookies and
	// server-rendered forms, so neither mixes CSRF with token auth.
	s.mux.HandleFunc("POST /api/auth/register", s.apiRegister)
	s.mux.HandleFunc("POST /api/auth/login", s.apiLogin)
	s.mux.HandleFunc("POST /api/auth/logout", s.apiLogout)
	s.mux.HandleFunc("GET /api/me", s.apiMe)
	s.mux.HandleFunc("GET /api/players/{username}", s.apiPlayer)
	s.mux.HandleFunc("GET /api/leaderboard", s.apiLeaderboard)
	s.mux.HandleFunc("GET /api/run", s.apiRun)
	s.mux.HandleFunc("GET /api/stats", s.apiStats)
	s.mux.HandleFunc("GET /api/deathmatch", s.apiDeathmatch)
	s.mux.HandleFunc("GET /api/ssm", s.apiSSM)
	s.mux.HandleFunc("GET /api/social", s.apiSocial)
	s.mux.HandleFunc("GET /api/social/chat", s.apiSocialChatGet)
	s.mux.HandleFunc("POST /api/social/chat", s.apiSocialChatPost)
	s.mux.HandleFunc("GET /api/news", s.apiNews)
	s.mux.HandleFunc("POST /api/news", s.apiNewsCreate)
	s.mux.HandleFunc("DELETE /api/news/{id}", s.apiNewsDelete)
	s.mux.HandleFunc("GET /api/clips", s.apiClipsList)
	s.mux.HandleFunc("GET /api/clips/featured", s.apiClipFeatured)
	s.mux.HandleFunc("POST /api/clips", s.apiClipUpload)
	s.mux.HandleFunc("GET /api/clips/{id}/demo", s.apiClipDemo)
	s.mux.HandleFunc("GET /api/clips/{id}/voice", s.apiClipVoice)
	s.mux.HandleFunc("GET /api/clips/{id}/video", s.apiClipVideo)
	s.mux.HandleFunc("GET /api/clips/{id}/source", s.apiClipSource)
	s.mux.HandleFunc("GET /api/clips/{id}/game", s.apiClipGameAudio)
	s.mux.HandleFunc("POST /api/clips/{id}/report", s.apiClipReport)
	s.mux.HandleFunc("DELETE /api/clips/{id}", s.apiClipDelete)

	// The lobby the game server browser and game servers speak (the same protocol as
	// the soldatreloaded-lobby service).
	s.mux.HandleFunc("POST /v1/servers", s.lobbyHeartbeat)
	s.mux.HandleFunc("DELETE /v1/servers", s.lobbyGoodbye)
	s.mux.HandleFunc("GET /v1/servers", s.lobbyServers)
	s.mux.HandleFunc("GET /v1/servers.txt", s.lobbyServersText)
}

func (s *Server) security(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		defer func() {
			if rec := recover(); rec != nil {
				s.log.Error("panic serving request", "path", r.URL.Path, "panic", rec)
				http.Error(w, "internal server error", http.StatusInternalServerError)
			}
		}()
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("X-Frame-Options", "DENY")
		w.Header().Set("Referrer-Policy", "strict-origin-when-cross-origin")
		w.Header().Set("Permissions-Policy", "camera=(), microphone=(), geolocation=()")
		w.Header().Set("Content-Security-Policy", "default-src 'self'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; script-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'self'; form-action 'self'")
		next.ServeHTTP(w, r)
	})
}

func (s *Server) clientIP(r *http.Request) string {
	if s.cfg.TrustProxy {
		if forwarded := r.Header.Get("X-Forwarded-For"); forwarded != "" {
			first := strings.TrimSpace(strings.Split(forwarded, ",")[0])
			if net.ParseIP(first) != nil {
				return first
			}
		}
		if real := strings.TrimSpace(r.Header.Get("X-Real-IP")); net.ParseIP(real) != nil {
			return real
		}
	}
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}

// ---------------------------------------------------------------------------------
// Sessions and CSRF for the website's plain HTML forms

const (
	sessionCookie = "sr_session"
	csrfCookie    = "sr_csrf"
)

func (s *Server) secureRequest(r *http.Request) bool {
	if s.cfg.CookieSecure {
		return true
	}
	if r.TLS != nil {
		return true
	}
	return strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https")
}

func randomToken(n int) (string, error) {
	buf := make([]byte, n)
	if _, err := rand.Read(buf); err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(buf), nil
}

func (s *Server) csrfToken(w http.ResponseWriter, r *http.Request) string {
	if c, err := r.Cookie(csrfCookie); err == nil && len(c.Value) >= 16 {
		return c.Value
	}
	token, err := randomToken(24)
	if err != nil {
		return ""
	}
	http.SetCookie(w, &http.Cookie{
		Name:     csrfCookie,
		Value:    token,
		Path:     "/",
		MaxAge:   int((24 * time.Hour).Seconds()),
		HttpOnly: true,
		Secure:   s.secureRequest(r),
		SameSite: http.SameSiteLaxMode,
	})
	return token
}

func (s *Server) validCSRF(r *http.Request) bool {
	c, err := r.Cookie(csrfCookie)
	if err != nil || c.Value == "" {
		return false
	}
	if err := r.ParseForm(); err != nil {
		return false
	}
	sent := r.PostForm.Get("csrf")
	if len(sent) != len(c.Value) {
		return false
	}
	return subtle.ConstantTimeCompare([]byte(sent), []byte(c.Value)) == 1
}

func (s *Server) setSessionCookie(w http.ResponseWriter, r *http.Request, raw string, expires time.Time) {
	http.SetCookie(w, &http.Cookie{
		Name:     sessionCookie,
		Value:    raw,
		Path:     "/",
		Expires:  expires,
		MaxAge:   int(time.Until(expires).Seconds()),
		HttpOnly: true,
		Secure:   s.secureRequest(r),
		SameSite: http.SameSiteLaxMode,
	})
}

func (s *Server) clearSessionCookie(w http.ResponseWriter, r *http.Request) {
	http.SetCookie(w, &http.Cookie{
		Name:     sessionCookie,
		Value:    "",
		Path:     "/",
		Expires:  time.Unix(0, 0),
		MaxAge:   -1,
		HttpOnly: true,
		Secure:   s.secureRequest(r),
		SameSite: http.SameSiteLaxMode,
	})
}

// webAccount is the account a browser session cookie names, nil for a visitor.
func (s *Server) webAccount(r *http.Request) *store.Account {
	c, err := r.Cookie(sessionCookie)
	if err != nil || c.Value == "" {
		return nil
	}
	a, err := s.store.SessionAccount(r.Context(), auth.TokenHash(c.Value), time.Now().Unix())
	if err != nil {
		return nil
	}
	return &a
}

func (s *Server) bearerAccount(r *http.Request) (*store.Account, error) {
	header := r.Header.Get("Authorization")
	if !strings.HasPrefix(header, "Bearer ") {
		return nil, errors.New("missing bearer token")
	}
	raw := strings.TrimSpace(strings.TrimPrefix(header, "Bearer "))
	if raw == "" {
		return nil, errors.New("missing bearer token")
	}
	a, err := s.store.SessionAccount(r.Context(), auth.TokenHash(raw), time.Now().Unix())
	if err != nil {
		return nil, err
	}
	return &a, nil
}

func (s *Server) issueSession(ctx context.Context, r *http.Request, accountID int64) (raw string, expires time.Time, err error) {
	raw, hash, err := auth.NewToken()
	if err != nil {
		return "", time.Time{}, err
	}
	now := time.Now()
	expires = now.Add(s.cfg.SessionTTL)
	if err := s.store.CreateSession(ctx, accountID, hash, now.Unix(), expires.Unix(), truncate(r.UserAgent(), 200)); err != nil {
		return "", time.Time{}, err
	}
	return raw, expires, nil
}

func (s *Server) newCSRF(w http.ResponseWriter, r *http.Request) string { return s.csrfToken(w, r) }

func truncate(text string, max int) string {
	if len(text) > max {
		return text[:max]
	}
	return text
}

func hashOf(text string) []byte {
	sum := sha256.Sum256([]byte(text))
	return sum[:]
}
