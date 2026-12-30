// Package web is the platform's public surface: the marketing and tutorial pages, the
// account system, player profiles and stats, and the server list. It is also the HTTP
// API the game client signs in through.
package web

import "time"

type Config struct {
	Addr                string
	DatabasePath        string
	PublicURL           string
	GameAddress         string
	GatherAddress       string
	GatherMachAddress   string
	GatherBackupAddress string
	GitHubRepository    string
	TrustProxy          bool
	CookieSecure        bool   // false: secure only when the request arrived over HTTPS
	FFmpegPath          string // ffmpeg binary used to transcode uploaded clip video to MP4
	AdminPasswordHash   string // PBKDF2 hash of the website admin password; empty disables /admin
	SessionTTL          time.Duration
	AdminSessionTTL     time.Duration
	LobbyTTL            time.Duration
	LobbyHeartbeat      time.Duration
	LobbyMaxPerIP       int
}

func DefaultConfig() Config {
	return Config{
		Addr:                ":8080",
		DatabasePath:        "gather.db",
		PublicURL:           "https://soldat.c0ns.gripe",
		GameAddress:         "soldat.c0ns.gripe:23073",
		GatherAddress:       "soldat.c0ns.gripe:23076", // NMS (current wire) gather server
		GatherMachAddress:   "soldat.c0ns.gripe:23074", // Mach (v0.14.0 wire) gather server
		GatherBackupAddress: "",
		GitHubRepository:    "tin0ob/soldatreloaded",
		TrustProxy:          true,
		FFmpegPath:          "ffmpeg",
		SessionTTL:          30 * 24 * time.Hour,
		AdminSessionTTL:     12 * time.Hour,
		LobbyTTL:            95 * time.Second,
		LobbyHeartbeat:      30 * time.Second,
		LobbyMaxPerIP:       16,
	}
}
