// Package auth hashes passwords and makes login tokens. Password hashing is PBKDF2-
// HMAC-SHA256 with 600,000 iterations, the OWASP 2023 floor for SHA-256, and a fresh
// 16-byte salt per account. The result is self-describing, so the cost can be raised
// later without making old hashes unreadable.
package auth

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"strconv"
	"strings"
)

const (
	iterations = 600_000
	saltBytes  = 16
	keyBytes   = 32
	prefix     = "pbkdf2-sha256"
	maxPass    = 72
	minPass    = 8
)

var (
	ErrShortPassword = errors.New("password must be at least 8 characters")
	ErrLongPassword  = errors.New("password must be at most 72 characters")
)

func pbkdf2(password string, salt []byte, iter, keyLen int) []byte {
	mac := hmac.New(sha256.New, []byte(password))
	hashLen := mac.Size()
	blocks := (keyLen + hashLen - 1) / hashLen
	out := make([]byte, 0, blocks*hashLen)
	var counter [4]byte
	for block := 1; block <= blocks; block++ {
		binary.BigEndian.PutUint32(counter[:], uint32(block))
		mac.Reset()
		mac.Write(salt)
		mac.Write(counter[:])
		u := mac.Sum(nil)
		t := make([]byte, hashLen)
		copy(t, u)
		for i := 1; i < iter; i++ {
			mac.Reset()
			mac.Write(u)
			u = mac.Sum(u[:0])
			for j := range t {
				t[j] ^= u[j]
			}
		}
		out = append(out, t...)
	}
	return out[:keyLen]
}

// HashPassword returns the encoded hash for storage.
func HashPassword(password string) (string, error) {
	if len(password) < minPass {
		return "", ErrShortPassword
	}
	if len(password) > maxPass {
		return "", ErrLongPassword
	}
	salt := make([]byte, saltBytes)
	if _, err := rand.Read(salt); err != nil {
		return "", err
	}
	key := pbkdf2(password, salt, iterations, keyBytes)
	return fmt.Sprintf("%s$%d$%s$%s", prefix, iterations, base64.RawStdEncoding.EncodeToString(salt), base64.RawStdEncoding.EncodeToString(key)), nil
}

// VerifyPassword reports whether password matches encoded. It is constant-time in the
// comparison of the derived key.
func VerifyPassword(encoded, password string) bool {
	parts := strings.Split(encoded, "$")
	if len(parts) != 4 || parts[0] != prefix {
		return false
	}
	iter, err := strconv.Atoi(parts[1])
	if err != nil || iter < 1 || iter > 5_000_000 {
		return false
	}
	salt, err := base64.RawStdEncoding.DecodeString(parts[2])
	if err != nil || len(salt) < 8 {
		return false
	}
	want, err := base64.RawStdEncoding.DecodeString(parts[3])
	if err != nil || len(want) == 0 || len(want) > 128 {
		return false
	}
	got := pbkdf2(password, salt, iter, len(want))
	return subtle.ConstantTimeCompare(got, want) == 1
}

// NewToken makes a 256-bit session token for a client and the SHA-256 the database
// stores. The raw token never reaches the database.
func NewToken() (raw string, hash []byte, err error) {
	buf := make([]byte, 32)
	if _, err = rand.Read(buf); err != nil {
		return "", nil, err
	}
	raw = base64.RawURLEncoding.EncodeToString(buf)
	return raw, TokenHash(raw), nil
}

// TokenHash is what sessions.token_hash holds and what both the website and the game
// server compute from the token a client sends.
func TokenHash(raw string) []byte {
	sum := sha256.Sum256([]byte(raw))
	return sum[:]
}

// ValidUsername allows 3 to 20 ASCII letters, digits, underscores, dots and hyphens.
// The same name is the player's gather name on the scoreboard.
func ValidUsername(name string) bool {
	if len(name) < 3 || len(name) > 20 {
		return false
	}
	for i := 0; i < len(name); i++ {
		c := name[i]
		ok := c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_' || c == '.' || c == '-'
		if !ok {
			return false
		}
	}
	return true
}

func CheckPassword(password string) error {
	if len(password) < minPass {
		return ErrShortPassword
	}
	if len(password) > maxPass {
		return ErrLongPassword
	}
	return nil
}
