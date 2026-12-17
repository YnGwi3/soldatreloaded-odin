package store

import (
	"errors"
	"strings"
)

var (
	ErrUsernameTaken = errors.New("username is already taken")
	ErrNotFound      = errors.New("not found")
	ErrSessionGone   = errors.New("session has expired")
)

func isUniqueErr(err error) bool {
	return err != nil && strings.Contains(strings.ToLower(err.Error()), "unique constraint")
}
