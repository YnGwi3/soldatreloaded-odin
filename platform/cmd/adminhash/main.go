// Command adminhash reads one admin-panel password from standard input and prints the
// PBKDF2 hash for ADMIN_PASSWORD_HASH. Reading the password from stdin keeps it out of
// shell history. Use a long random password; the hash is safe to keep in .env.
//
//	read -rs PANEL_PASSWORD
//	printf '%s' "$PANEL_PASSWORD" | go run ./cmd/adminhash
package main

import (
	"fmt"
	"io"
	"os"
	"strings"

	"soldatreloaded/platform/internal/auth"
)

func main() {
	input, err := io.ReadAll(io.LimitReader(os.Stdin, 4096))
	if err != nil {
		fmt.Fprintln(os.Stderr, "adminhash: read password:", err)
		os.Exit(1)
	}
	password := strings.TrimRight(string(input), "\r\n")
	hash, err := auth.HashPassword(password)
	if err != nil {
		fmt.Fprintln(os.Stderr, "adminhash:", err)
		os.Exit(1)
	}
	fmt.Println(hash)
}
