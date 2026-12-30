// The Soldat Reloaded platform: website, account API, player stats and the server
// browser's lobby, served as one process against the shared gather database.
package main

import (
	"context"
	"errors"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"syscall"
	"time"

	"soldatreloaded/platform/internal/store"
	"soldatreloaded/platform/internal/web"
)

func env(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

func envBool(key string, fallback bool) bool {
	v := os.Getenv(key)
	if v == "" {
		return fallback
	}
	parsed, err := strconv.ParseBool(v)
	if err != nil {
		return fallback
	}
	return parsed
}

func main() {
	logger := slog.New(slog.NewTextHandler(os.Stderr, &slog.HandlerOptions{Level: slog.LevelInfo}))
	slog.SetDefault(logger)

	cfg := web.DefaultConfig()
	cfg.Addr = env("LISTEN_ADDR", cfg.Addr)
	cfg.DatabasePath = env("DATABASE_PATH", cfg.DatabasePath)
	cfg.PublicURL = env("PUBLIC_URL", cfg.PublicURL)
	cfg.GameAddress = env("GAME_ADDRESS", cfg.GameAddress)
	cfg.GatherAddress = env("GATHER_ADDRESS", cfg.GatherAddress)
	cfg.GatherMachAddress = env("GATHER_MACH_ADDRESS", cfg.GatherMachAddress)
	cfg.GatherBackupAddress = env("GATHER_BACKUP_ADDRESS", cfg.GatherBackupAddress)
	cfg.GitHubRepository = env("GITHUB_REPOSITORY", cfg.GitHubRepository)
	cfg.TrustProxy = envBool("TRUST_PROXY", cfg.TrustProxy)
	cfg.CookieSecure = envBool("COOKIE_SECURE", cfg.CookieSecure)
	cfg.FFmpegPath = env("FFMPEG_PATH", cfg.FFmpegPath)
	cfg.AdminPasswordHash = env("ADMIN_PASSWORD_HASH", cfg.AdminPasswordHash)

	if cfg.DatabasePath != ":memory:" {
		if dir := filepath.Dir(cfg.DatabasePath); dir != "." && dir != "" {
			if err := os.MkdirAll(dir, 0o755); err != nil {
				logger.Error("make database directory", "err", err)
				os.Exit(1)
			}
		}
	}
	st, err := store.Open(cfg.DatabasePath)
	if err != nil {
		logger.Error("open database", "path", cfg.DatabasePath, "err", err)
		os.Exit(1)
	}
	defer st.Close()

	srv, err := web.New(cfg, st, logger)
	if err != nil {
		logger.Error("build web server", "err", err)
		os.Exit(1)
	}
	httpSrv := &http.Server{
		Addr:              cfg.Addr,
		Handler:           srv.Handler(),
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       10 * time.Second,
		WriteTimeout:      30 * time.Second,
		IdleTimeout:       60 * time.Second,
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	go func() {
		<-ctx.Done()
		shutdown, cancel := context.WithTimeout(context.Background(), 8*time.Second)
		defer cancel()
		_ = httpSrv.Shutdown(shutdown)
	}()

	logger.Info("platform listening", "addr", cfg.Addr, "public_url", cfg.PublicURL, "database", cfg.DatabasePath)
	if err := httpSrv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		logger.Error("serve", "err", err)
		os.Exit(1)
	}
}
