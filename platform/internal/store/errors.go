package store

import (
	"errors"
	"strings"
)

var (
	ErrUsernameTaken = errors.New("username is already taken")
	ErrNotFound      = errors.New("not found")
	ErrSessionGone   = errors.New("session has expired")
	ErrGatherLive    = errors.New("a live gather cannot be deleted")
	ErrGatherActive  = errors.New("a gather is currently live; wait for it to finish before deleting a completed gather")
	ErrGatherLegacy  = errors.New("a gather rated before TrueSkill cannot be recalculated")
	ErrRatingHistory = errors.New("the TrueSkill history could not be reconstructed")

	// Profile customisation.
	ErrInvalidFaction = errors.New("faction must be empty, communists or fascists")
	ErrInvalidPrivacy = errors.New("profile visibility must be public, friends or private")
	ErrGenderTooLong  = errors.New("gender must be at most 40 characters")
	ErrHobbiesTooLong = errors.New("hobbies must be at most 200 characters")
	ErrAvatarType     = errors.New("avatar must be a PNG, JPEG or WebP image")
	ErrAvatarTooLarge = errors.New("avatar must be at most 512 KiB")

	// Clans.
	ErrInvalidClanName     = errors.New("clan name must be 3 to 32 characters")
	ErrInvalidClanTag      = errors.New("clan tag must be 2 to 6 printable characters")
	ErrClanNameTaken       = errors.New("clan name is already taken")
	ErrClanTagTaken        = errors.New("clan tag is already taken")
	ErrClanFactionRequired = errors.New("choose a faction before creating or joining a clan")
	ErrClanFactionMismatch = errors.New("you can only join a clan of your own faction")
	ErrClanFactionLocked   = errors.New("you are in a clan; leave or disband it before changing faction")
	ErrAlreadyInClan       = errors.New("you are already in a clan")
	ErrNotInClan           = errors.New("you are not in a clan")
	ErrClanFull            = errors.New("clan is full")
	ErrClanNotFound        = errors.New("no clan has that tag or name")
	ErrOwnerCannotLeave    = errors.New("the clan owner must disband the clan instead of leaving")
	ErrNotClanOwner        = errors.New("only the clan owner can disband the clan")

	// Friends.
	ErrCannotFriendSelf = errors.New("you cannot add yourself as a friend")
	ErrPlayerNotFound   = errors.New("no player by that name")
	ErrRequestNotFound  = errors.New("friend request is no longer pending")

	// Social chat.
	ErrInvalidChatChannel  = errors.New("channel must be faction, clan or dm")
	ErrInvalidChatText     = errors.New("message must be 1 to 200 characters on one line")
	ErrChatFactionRequired = errors.New("choose a faction before using faction chat")
	ErrChatClanRequired    = errors.New("join a clan before using clan chat")
	ErrChatDMNoTarget      = errors.New("a direct message needs a recipient username")
	ErrChatDMSelf          = errors.New("you cannot send a direct message to yourself")
	ErrChatDMNotFriends    = errors.New("you can only send a direct message to a friend")
)

func isUniqueErr(err error) bool {
	return err != nil && strings.Contains(strings.ToLower(err.Error()), "unique constraint")
}

func isForeignKeyErr(err error) bool {
	return err != nil && strings.Contains(strings.ToLower(err.Error()), "foreign key constraint")
}
