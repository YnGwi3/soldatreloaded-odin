package web

import (
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"sort"
	"strings"
	"sync"
	"time"
)

// lobbyRegistry is the server browser's list, held in memory as the original
// soldatreloaded-lobby holds it: a game server heartbeats, the lobby lists the address
// it advertises, and an entry expires TTL after its last heartbeat.
type lobbyRegistry struct {
	mu       sync.Mutex
	ttl      time.Duration
	maxPerIP int
	servers  map[string]lobbyEntry
}

type lobbyEntry struct {
	Address  string
	Port     int
	SourceIP string
	LastSeen time.Time
}

func newLobbyRegistry(ttl time.Duration, maxPerIP int) *lobbyRegistry {
	return &lobbyRegistry{ttl: ttl, maxPerIP: maxPerIP, servers: map[string]lobbyEntry{}}
}

func lobbyKey(address string, port int) string { return fmt.Sprintf("%s:%d", address, port) }

func (l *lobbyRegistry) expire(now time.Time) {
	for k, e := range l.servers {
		if now.Sub(e.LastSeen) > l.ttl {
			delete(l.servers, k)
		}
	}
}

func publicIPv4(text string) (string, bool) {
	ip := net.ParseIP(strings.TrimSpace(text))
	if ip == nil {
		return "", false
	}
	v4 := ip.To4()
	if v4 == nil {
		return "", false
	}
	if ip.IsLoopback() || ip.IsPrivate() || ip.IsUnspecified() || ip.IsLinkLocalUnicast() || ip.IsMulticast() {
		return "", false
	}
	return v4.String(), true
}

func validSourceIPv4(text string) bool {
	ip := net.ParseIP(text)
	return ip != nil && ip.To4() != nil
}

type lobbyHeartbeatBody struct {
	Port    int    `json:"port"`
	Address string `json:"address"`
}

func (s *Server) lobbyHeartbeat(w http.ResponseWriter, r *http.Request) {
	var body lobbyHeartbeatBody
	r.Body = http.MaxBytesReader(w, r.Body, 4<<10)
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body.Port < 1 || body.Port > 65535 {
		writeError(w, http.StatusBadRequest, "send a game port from 1 to 65535")
		return
	}
	source := s.clientIP(r)
	// The deployed lobby is reachable over IPv4 only because ENet 1.3 is; behind a proxy
	// the source is the proxy, while the server can advertise the address players reach.
	address := strings.TrimSpace(body.Address)
	if address != "" {
		v4, ok := publicIPv4(address)
		if !ok {
			writeError(w, http.StatusBadRequest, "address must be a public IPv4 address")
			return
		}
		address = v4
	} else {
		if !validSourceIPv4(source) {
			writeError(w, http.StatusBadRequest, "advertise an IPv4 address")
			return
		}
		address = source
	}
	now := time.Now()
	key := lobbyKey(address, body.Port)
	l := s.lobby
	l.mu.Lock()
	l.expire(now)
	_, exists := l.servers[key]
	if !exists {
		count := 0
		for _, e := range l.servers {
			if e.SourceIP == source {
				count++
			}
		}
		if count >= l.maxPerIP {
			l.mu.Unlock()
			writeError(w, http.StatusTooManyRequests, "too many servers from this address")
			return
		}
	}
	l.servers[key] = lobbyEntry{Address: address, Port: body.Port, SourceIP: source, LastSeen: now}
	l.mu.Unlock()
	w.Header().Set("Content-Type", "application/json")
	writeJSON(w, http.StatusOK, map[string]any{
		"address":           address,
		"port":              body.Port,
		"heartbeat_seconds": int(s.cfg.LobbyHeartbeat / time.Second),
	})
}

func (s *Server) lobbyGoodbye(w http.ResponseWriter, r *http.Request) {
	var body lobbyHeartbeatBody
	r.Body = http.MaxBytesReader(w, r.Body, 4<<10)
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body.Port < 1 || body.Port > 65535 {
		writeError(w, http.StatusBadRequest, "send a game port from 1 to 65535")
		return
	}
	source := s.clientIP(r)
	address := strings.TrimSpace(body.Address)
	if address == "" {
		address = source
	}
	l := s.lobby
	l.mu.Lock()
	key := lobbyKey(address, body.Port)
	if e, ok := l.servers[key]; ok && e.SourceIP == source {
		delete(l.servers, key)
	}
	l.mu.Unlock()
	w.WriteHeader(http.StatusNoContent)
}

func (l *lobbyRegistry) list(now time.Time) []lobbyEntry {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.expire(now)
	out := make([]lobbyEntry, 0, len(l.servers))
	for _, e := range l.servers {
		out = append(out, e)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Address != out[j].Address {
			return out[i].Address < out[j].Address
		}
		return out[i].Port < out[j].Port
	})
	return out
}

func (s *Server) lobbyServers(w http.ResponseWriter, r *http.Request) {
	servers := make([]map[string]any, 0)
	for _, e := range s.lobby.list(time.Now()) {
		servers = append(servers, map[string]any{
			"address":   e.Address,
			"port":      e.Port,
			"last_seen": e.LastSeen.UTC().Format(time.RFC3339),
		})
	}
	writeJSON(w, http.StatusOK, map[string]any{"servers": servers})
}

func (s *Server) lobbyServersText(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	for _, e := range s.lobby.list(time.Now()) {
		_, _ = fmt.Fprintf(w, "%s:%d\n", e.Address, e.Port)
	}
}
