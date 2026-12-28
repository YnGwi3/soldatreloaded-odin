package web

import (
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"soldatreloaded/platform/internal/auth"
	"soldatreloaded/platform/internal/store"
)

const (
	// maxProfileRequestBytes leaves room for a 512 KiB avatar plus multipart overhead;
	// larger requests are cut off while parsing.
	maxProfileRequestBytes = 2 << 20
	maxAvatarMemory        = 1 << 20
)

type settingsData struct {
	Base
	Profile store.ProfileDetails
	InClan  bool
	Notice  string
	Error   string
}

// webAccountOrLogin returns the signed-in web account, or redirects to the login page with
// next pointing back at the given page and reports false.
func (s *Server) webAccountOrLogin(w http.ResponseWriter, r *http.Request, next string) (*store.Account, bool) {
	if a := s.webAccount(r); a != nil {
		return a, true
	}
	http.Redirect(w, r, "/login?next="+url.QueryEscape(next), http.StatusSeeOther)
	return nil, false
}

// redirectWithMessage sends the browser back to path with a notice or an error in the
// query string, so the page can show it after the redirect.
func redirectWithMessage(w http.ResponseWriter, r *http.Request, path, notice, errMsg string) {
	q := url.Values{}
	if notice != "" {
		q.Set("notice", notice)
	}
	if errMsg != "" {
		q.Set("error", errMsg)
	}
	if encoded := q.Encode(); encoded != "" {
		path += "?" + encoded
	}
	http.Redirect(w, r, path, http.StatusSeeOther)
}

func (s *Server) pageSettingsProfile(w http.ResponseWriter, r *http.Request) {
	account, ok := s.webAccountOrLogin(w, r, "/settings/profile")
	if !ok {
		return
	}
	ctx := r.Context()
	details, err := s.store.ProfileDetailsFor(ctx, account.ID)
	if err != nil {
		s.log.Error("profile settings", "err", err)
		http.Error(w, "could not read your profile", http.StatusInternalServerError)
		return
	}
	clan, err := s.store.ClanForAccount(ctx, account.ID)
	if err != nil {
		s.log.Error("profile settings clan", "err", err)
		http.Error(w, "could not read your profile", http.StatusInternalServerError)
		return
	}
	s.render(w, r, "settings", http.StatusOK, settingsData{
		Base:    s.baseFor(w, r, "Profile settings — Soldat Reloaded", "Choose your faction, write a little about yourself and upload an avatar for your Soldat Reloaded profile. Soldat Reloaded is LGBTQIA+ friendly and everyone is welcome."),
		Profile: details,
		InClan:  clan != nil,
		Notice:  truncate(r.URL.Query().Get("notice"), 300),
		Error:   truncate(r.URL.Query().Get("error"), 300),
	})
}

// settingsProfilePost saves the faction, gender, hobbies and optional avatar, then
// redirects back to the settings page with a notice or an error. The avatar is validated
// before anything is written so a rejected upload does not half-save the profile.
func (s *Server) settingsProfilePost(w http.ResponseWriter, r *http.Request) {
	account, ok := s.webAccountOrLogin(w, r, "/settings/profile")
	if !ok {
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, maxProfileRequestBytes)
	// URL-encoded posts parse fine here too; ParseMultipartForm only reports
	// ErrNotMultipart for them after ParseForm has already filled in the fields.
	if err := r.ParseMultipartForm(maxAvatarMemory); err != nil && !errors.Is(err, http.ErrNotMultipart) {
		redirectWithMessage(w, r, "/settings/profile", "", "Could not read the form. Avatars must be PNG, JPEG or WebP images of at most 512 KiB.")
		return
	}
	if r.MultipartForm != nil {
		defer r.MultipartForm.RemoveAll()
	}
	if !s.validCSRF(r) {
		http.Error(w, "That form expired. Go back and try again.", http.StatusBadRequest)
		return
	}
	faction := r.PostForm.Get("faction")
	gender := r.PostForm.Get("gender")
	hobbies := r.PostForm.Get("hobbies")
	privacy := r.PostForm.Get("privacy")
	removeAvatar := r.PostForm.Get("remove_avatar") != ""

	var (
		avatarData    []byte
		avatarAttempt bool
	)
	if file, header, err := r.FormFile("avatar"); err == nil {
		defer file.Close()
		if header != nil && header.Filename != "" {
			avatarAttempt = true
		}
		data, readErr := io.ReadAll(io.LimitReader(file, store.MaxAvatarBytes+1))
		if readErr != nil {
			redirectWithMessage(w, r, "/settings/profile", "", "Could not read the avatar. Try again.")
			return
		}
		if avatarAttempt || len(data) > 0 {
			avatarAttempt = true
			avatarData = data
		}
	} else if !errors.Is(err, http.ErrMissingFile) && !errors.Is(err, http.ErrNotMultipart) {
		redirectWithMessage(w, r, "/settings/profile", "", "Could not read the avatar. Try again.")
		return
	}

	// Remove wins over a file selected in the same submission.
	if avatarAttempt && !removeAvatar {
		if _, err := store.ValidateAvatar(avatarData); err != nil {
			redirectWithMessage(w, r, "/settings/profile", "", socialErrorMessage(err))
			return
		}
	}
	now := time.Now().Unix()
	if err := s.store.SaveProfileWithPrivacy(r.Context(), account.ID, faction, gender, hobbies, privacy, now); err != nil {
		redirectWithMessage(w, r, "/settings/profile", "", socialErrorMessage(err))
		return
	}
	notice := "Profile saved."
	switch {
	case removeAvatar:
		if err := s.store.RemoveAvatar(r.Context(), account.ID); err != nil {
			s.log.Error("remove avatar", "err", err)
			redirectWithMessage(w, r, "/settings/profile", "", "The profile was saved, but the avatar could not be removed.")
			return
		}
		notice = "Profile saved, avatar removed."
	case avatarAttempt:
		if err := s.store.SetAvatar(r.Context(), account.ID, avatarData, now); err != nil {
			s.log.Error("set avatar", "err", err)
			redirectWithMessage(w, r, "/settings/profile", "", "The profile was saved, but the avatar could not be updated.")
			return
		}
		notice = "Profile saved, avatar updated."
	}
	redirectWithMessage(w, r, "/settings/profile", notice, "")
}

// pageAvatar serves the stored avatar for a username with the detected content type and
// cache headers. An unknown player or a player without an avatar is a 404.
func (s *Server) pageAvatar(w http.ResponseWriter, r *http.Request) {
	username := strings.TrimSpace(r.PathValue("username"))
	if !auth.ValidUsername(username) {
		http.NotFound(w, r)
		return
	}
	av, err := s.store.AvatarByUsername(r.Context(), username)
	if errors.Is(err, store.ErrNotFound) {
		http.NotFound(w, r)
		return
	}
	if err != nil {
		s.log.Error("avatar", "err", err)
		http.Error(w, "could not read the avatar", http.StatusInternalServerError)
		return
	}
	profile, err := s.store.ProfileByUsername(r.Context(), username)
	if errors.Is(err, store.ErrNotFound) {
		http.NotFound(w, r)
		return
	}
	if err != nil {
		s.log.Error("avatar privacy", "err", err)
		http.Error(w, "could not check avatar privacy", http.StatusInternalServerError)
		return
	}
	visible, err := s.profileVisible(r.Context(), s.viewerAccountID(r), profile.Account.ID)
	if err != nil {
		s.log.Error("avatar privacy", "err", err)
		http.Error(w, "could not check avatar privacy", http.StatusInternalServerError)
		return
	}
	if !visible {
		http.NotFound(w, r)
		return
	}
	mime := av.MIME
	switch mime {
	case "image/png", "image/jpeg", "image/webp":
	default:
		mime = "application/octet-stream"
	}
	etag := fmt.Sprintf(`"avatar-%d"`, av.UpdatedAt)
	w.Header().Set("Content-Type", mime)
	w.Header().Set("Cache-Control", "private, no-store")
	w.Header().Set("ETag", etag)
	if r.Header.Get("If-None-Match") == etag {
		w.WriteHeader(http.StatusNotModified)
		return
	}
	w.Header().Set("Content-Length", strconv.Itoa(len(av.Data)))
	_, _ = w.Write(av.Data)
}
