package web

import (
	"database/sql"
	"errors"
	"fmt"
	"net/http"
	"strconv"
	"strings"
	"time"

	"soldatreloaded/platform/internal/store"
)

type socialData struct {
	Base
	Profile          store.ProfileDetails
	Clan             *store.Clan
	Clans            []store.Clan
	Friends          []store.Friend
	IncomingRequests []store.FriendRequest
	OutgoingRequests []store.FriendRequest
	Notice           string
	Error            string
}

func (s *Server) pageSocial(w http.ResponseWriter, r *http.Request) {
	account, ok := s.webAccountOrLogin(w, r, "/social")
	if !ok {
		return
	}
	ctx := r.Context()
	details, err := s.store.ProfileDetailsFor(ctx, account.ID)
	if err != nil {
		s.log.Error("social profile", "err", err)
		http.Error(w, "could not read your profile", http.StatusInternalServerError)
		return
	}
	clan, err := s.store.ClanForAccount(ctx, account.ID)
	if err != nil {
		s.log.Error("social clan", "err", err)
		http.Error(w, "could not read your clan", http.StatusInternalServerError)
		return
	}
	clans, err := s.store.Clans(ctx)
	if err != nil {
		s.log.Error("social clans", "err", err)
		http.Error(w, "could not read the clans", http.StatusInternalServerError)
		return
	}
	// Mark the viewer's own clan in the list so the page can show it as theirs.
	if clan != nil {
		for i := range clans {
			if clans[i].ID == clan.ID {
				clans[i].Role = clan.Role
			}
		}
	}
	friends, err := s.store.Friends(ctx, account.ID)
	if err != nil {
		s.log.Error("social friends", "err", err)
		http.Error(w, "could not read your friends", http.StatusInternalServerError)
		return
	}
	incoming, err := s.store.IncomingFriendRequests(ctx, account.ID)
	if err != nil {
		s.log.Error("social incoming requests", "err", err)
		http.Error(w, "could not read your friend requests", http.StatusInternalServerError)
		return
	}
	outgoing, err := s.store.OutgoingFriendRequests(ctx, account.ID)
	if err != nil {
		s.log.Error("social outgoing requests", "err", err)
		http.Error(w, "could not read your friend requests", http.StatusInternalServerError)
		return
	}
	if err := s.protectFriendRows(ctx, account.ID, friends); err != nil {
		s.log.Error("social friend privacy", "err", err)
		http.Error(w, "could not check friend privacy", http.StatusInternalServerError)
		return
	}
	if err := s.protectFriendRequests(ctx, account.ID, incoming); err != nil {
		s.log.Error("social incoming request privacy", "err", err)
		http.Error(w, "could not check friend privacy", http.StatusInternalServerError)
		return
	}
	if err := s.protectFriendRequests(ctx, account.ID, outgoing); err != nil {
		s.log.Error("social outgoing request privacy", "err", err)
		http.Error(w, "could not check friend privacy", http.StatusInternalServerError)
		return
	}
	s.render(w, r, "social", http.StatusOK, socialData{
		Base:             s.baseFor(w, r, "Social — Soldat Reloaded", "Your faction, clan and friends in Soldat Reloaded: create or join a clan and add friends by username."),
		Profile:          details,
		Clan:             clan,
		Clans:            clans,
		Friends:          friends,
		IncomingRequests: incoming,
		OutgoingRequests: outgoing,
		Notice:           truncate(r.URL.Query().Get("notice"), 300),
		Error:            truncate(r.URL.Query().Get("error"), 300),
	})
}

// socialActionAccount authorises a social POST: guests are redirected to the login page
// and a missing or stale CSRF token is rejected with 400 before anything changes.
func (s *Server) socialActionAccount(w http.ResponseWriter, r *http.Request) (*store.Account, bool) {
	account, ok := s.webAccountOrLogin(w, r, "/social")
	if !ok {
		return nil, false
	}
	if !s.validCSRF(r) {
		http.Error(w, "That form expired. Go back and try again.", http.StatusBadRequest)
		return nil, false
	}
	return account, true
}

func (s *Server) socialClanCreate(w http.ResponseWriter, r *http.Request) {
	account, ok := s.socialActionAccount(w, r)
	if !ok {
		return
	}
	clan, err := s.store.CreateClan(r.Context(), account.ID, r.PostForm.Get("name"), r.PostForm.Get("tag"), time.Now().Unix())
	if err != nil {
		redirectWithMessage(w, r, "/social", "", socialErrorMessage(err))
		return
	}
	redirectWithMessage(w, r, "/social", fmt.Sprintf("Clan created: [%s] %s.", clan.Tag, clan.Name), "")
}

func (s *Server) socialClanJoin(w http.ResponseWriter, r *http.Request) {
	account, ok := s.socialActionAccount(w, r)
	if !ok {
		return
	}
	clan, err := s.store.JoinClan(r.Context(), account.ID, r.PostForm.Get("tag"), time.Now().Unix())
	if err != nil {
		redirectWithMessage(w, r, "/social", "", socialErrorMessage(err))
		return
	}
	redirectWithMessage(w, r, "/social", fmt.Sprintf("You joined [%s] %s.", clan.Tag, clan.Name), "")
}

func (s *Server) socialClanLeave(w http.ResponseWriter, r *http.Request) {
	account, ok := s.socialActionAccount(w, r)
	if !ok {
		return
	}
	if err := s.store.LeaveClan(r.Context(), account.ID); err != nil {
		redirectWithMessage(w, r, "/social", "", socialErrorMessage(err))
		return
	}
	redirectWithMessage(w, r, "/social", "You left your clan.", "")
}

func (s *Server) socialClanDisband(w http.ResponseWriter, r *http.Request) {
	account, ok := s.socialActionAccount(w, r)
	if !ok {
		return
	}
	if err := s.store.DisbandClan(r.Context(), account.ID); err != nil {
		redirectWithMessage(w, r, "/social", "", socialErrorMessage(err))
		return
	}
	redirectWithMessage(w, r, "/social", "Clan disbanded.", "")
}

func (s *Server) socialFriendAdd(w http.ResponseWriter, r *http.Request) {
	account, ok := s.socialActionAccount(w, r)
	if !ok {
		return
	}
	username := strings.TrimSpace(r.PostForm.Get("username"))
	if username == "" {
		redirectWithMessage(w, r, "/social", "", "Type a player's username to add them.")
		return
	}
	target, err := s.store.AccountByUsername(r.Context(), username)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) || errors.Is(err, store.ErrNotFound) {
			redirectWithMessage(w, r, "/social", "", "No player by that name.")
			return
		}
		s.log.Error("friend add lookup", "err", err)
		redirectWithMessage(w, r, "/social", "", socialErrorMessage(err))
		return
	}
	outcome, err := s.store.SendFriendRequest(r.Context(), account.ID, target.ID, time.Now().Unix())
	if err != nil {
		redirectWithMessage(w, r, "/social", "", socialErrorMessage(err))
		return
	}
	var notice string
	switch outcome {
	case store.FriendRequestSent:
		notice = fmt.Sprintf("Friend request sent to %s.", target.Username)
	case store.FriendRequestAlreadySent:
		notice = fmt.Sprintf("You already sent %s a friend request.", target.Username)
	case store.FriendRequestAlreadyFriends:
		notice = fmt.Sprintf("You and %s are already friends.", target.Username)
	case store.FriendRequestAutoAccepted:
		notice = fmt.Sprintf("You and %s are now friends.", target.Username)
	default:
		notice = "Friend request handled."
	}
	redirectWithMessage(w, r, "/social", notice, "")
}

// formAccountID reads the hidden account_id field the friend forms carry.
func formAccountID(r *http.Request) (int64, bool) {
	id, err := strconv.ParseInt(strings.TrimSpace(r.PostForm.Get("account_id")), 10, 64)
	if err != nil || id <= 0 {
		return 0, false
	}
	return id, true
}

func (s *Server) socialFriendAccept(w http.ResponseWriter, r *http.Request) {
	account, ok := s.socialActionAccount(w, r)
	if !ok {
		return
	}
	other, ok := formAccountID(r)
	if !ok {
		redirectWithMessage(w, r, "/social", "", "That player is not valid.")
		return
	}
	if err := s.store.AcceptFriendRequest(r.Context(), account.ID, other, time.Now().Unix()); err != nil {
		redirectWithMessage(w, r, "/social", "", socialErrorMessage(err))
		return
	}
	redirectWithMessage(w, r, "/social", "Friend request accepted.", "")
}

func (s *Server) socialFriendDecline(w http.ResponseWriter, r *http.Request) {
	account, ok := s.socialActionAccount(w, r)
	if !ok {
		return
	}
	other, ok := formAccountID(r)
	if !ok {
		redirectWithMessage(w, r, "/social", "", "That player is not valid.")
		return
	}
	if err := s.store.DeclineFriendRequest(r.Context(), account.ID, other); err != nil {
		redirectWithMessage(w, r, "/social", "", socialErrorMessage(err))
		return
	}
	redirectWithMessage(w, r, "/social", "Friend request declined.", "")
}

func (s *Server) socialFriendRemove(w http.ResponseWriter, r *http.Request) {
	account, ok := s.socialActionAccount(w, r)
	if !ok {
		return
	}
	other, ok := formAccountID(r)
	if !ok {
		redirectWithMessage(w, r, "/social", "", "That player is not valid.")
		return
	}
	if err := s.store.RemoveFriend(r.Context(), account.ID, other); err != nil {
		redirectWithMessage(w, r, "/social", "", socialErrorMessage(err))
		return
	}
	redirectWithMessage(w, r, "/social", "Friend removed.", "")
}

func (s *Server) socialFriendCancel(w http.ResponseWriter, r *http.Request) {
	account, ok := s.socialActionAccount(w, r)
	if !ok {
		return
	}
	other, ok := formAccountID(r)
	if !ok {
		redirectWithMessage(w, r, "/social", "", "That player is not valid.")
		return
	}
	if err := s.store.CancelFriendRequest(r.Context(), account.ID, other); err != nil {
		redirectWithMessage(w, r, "/social", "", socialErrorMessage(err))
		return
	}
	redirectWithMessage(w, r, "/social", "Friend request cancelled.", "")
}

// socialErrorMessage turns a store error into a short message a player can act on.
func socialErrorMessage(err error) string {
	switch {
	case errors.Is(err, store.ErrInvalidFaction):
		return "Choose Communists, Fascists or no faction."
	case errors.Is(err, store.ErrInvalidPrivacy):
		return "Choose public, friends and clanmates, or private."
	case errors.Is(err, store.ErrGenderTooLong):
		return "Gender can be at most 40 characters."
	case errors.Is(err, store.ErrHobbiesTooLong):
		return "Hobbies can be at most 200 characters."
	case errors.Is(err, store.ErrAvatarType):
		return "Avatar must be a PNG, JPEG or WebP image."
	case errors.Is(err, store.ErrAvatarTooLarge):
		return "Avatars can be at most 512 KiB."
	case errors.Is(err, store.ErrInvalidClanName):
		return "Clan name must be 3 to 32 characters."
	case errors.Is(err, store.ErrInvalidClanTag):
		return "Clan tag must be 2 to 6 printable characters."
	case errors.Is(err, store.ErrClanNameTaken):
		return "That clan name is already taken."
	case errors.Is(err, store.ErrClanTagTaken):
		return "That clan tag is already taken."
	case errors.Is(err, store.ErrClanFactionRequired):
		return "Choose a faction in profile settings before creating or joining a clan."
	case errors.Is(err, store.ErrClanFactionMismatch):
		return "You can only join a clan of your own faction."
	case errors.Is(err, store.ErrClanFactionLocked):
		return "You are in a clan. Leave or disband it before changing faction."
	case errors.Is(err, store.ErrAlreadyInClan):
		return "You are already in a clan. Leave it before joining another."
	case errors.Is(err, store.ErrNotInClan):
		return "You are not in a clan."
	case errors.Is(err, store.ErrClanFull):
		return "That clan is full (12 members at most)."
	case errors.Is(err, store.ErrClanNotFound):
		return "No clan has that tag or name."
	case errors.Is(err, store.ErrOwnerCannotLeave):
		return "You own your clan. Disband it instead of leaving."
	case errors.Is(err, store.ErrNotClanOwner):
		return "Only the clan owner can disband it."
	case errors.Is(err, store.ErrCannotFriendSelf):
		return "You cannot add yourself as a friend."
	case errors.Is(err, store.ErrPlayerNotFound), errors.Is(err, store.ErrNotFound):
		return "No player by that name."
	case errors.Is(err, store.ErrRequestNotFound):
		return "That friend request is no longer pending."
	}
	return "Something went wrong. Please try again."
}
