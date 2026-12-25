package web

import (
	"context"
	"encoding/json"
	"net/http"
	"net/url"
	"strings"
	"testing"

	"soldatreloaded/platform/internal/store"
)

func TestProfilePrivacySettingsAndViewerAccess(t *testing.T) {
	ts, _, st := newTestServer(t)
	aliceClient, aliceAuth := webRegister(t, ts, "Alice")
	bobClient, bobAuth := webRegister(t, ts, "Bob")
	base := ts.URL
	ctx := context.Background()

	settings := get(t, aliceClient, base+"/settings/profile")
	settingsPage := body(t, settings)
	if !strings.Contains(settingsPage, `name="privacy"`) || !strings.Contains(settingsPage, `value="public" selected`) {
		t.Fatal("profile settings do not default to public visibility")
	}
	resp, _ := postForm(t, aliceClient, base+"/settings/profile", url.Values{
		"csrf": {csrfFor(t, aliceClient, base)}, "faction": {store.FactionCommunists}, "gender": {"she/her"},
		"hobbies": {"gathers"}, "privacy": {store.PrivacyFriends},
	})
	if resp.StatusCode != http.StatusSeeOther {
		t.Fatalf("save friends-only visibility: %d", resp.StatusCode)
	}
	details, err := st.ProfileDetailsFor(ctx, aliceAuth.Account.ID)
	if err != nil || details.Privacy != store.PrivacyFriends {
		t.Fatalf("saved visibility: %+v %v", details, err)
	}
	if err := st.SetAvatar(ctx, aliceAuth.Account.ID, webTestPNG(t), 1_800_000_000); err != nil {
		t.Fatal(err)
	}

	resp = get(t, bobClient, base+"/player/Alice")
	privatePage := body(t, resp)
	if resp.StatusCode != http.StatusOK || !strings.Contains(privatePage, "This profile is private") ||
		!strings.Contains(privatePage, ">1000</b>") || strings.Contains(privatePage, "Joined ") ||
		strings.Contains(privatePage, "rated gather") || strings.Contains(privatePage, "she/her") {
		t.Fatalf("friends-only profile leaked details or hid public MMR: %d %s", resp.StatusCode, privatePage)
	}
	avatarResp := get(t, bobClient, base+"/avatars/Alice")
	body(t, avatarResp)
	if avatarResp.StatusCode != http.StatusNotFound {
		t.Fatalf("private avatar status %d, want 404", avatarResp.StatusCode)
	}

	apiReq, err := http.NewRequest(http.MethodGet, base+"/api/players/Alice", nil)
	if err != nil {
		t.Fatal(err)
	}
	apiResp, err := ts.Client().Do(apiReq)
	if err != nil {
		t.Fatal(err)
	}
	apiText := body(t, apiResp)
	var hidden store.Profile
	if apiResp.StatusCode != http.StatusOK || json.Unmarshal([]byte(apiText), &hidden) != nil ||
		!hidden.Private || hidden.Account.MMR != 1000 || hidden.Account.CreatedAt != 0 ||
		hidden.Stats.Matches != 0 || hidden.Gender != "" {
		t.Fatalf("private profile API response: %d %+v %s", apiResp.StatusCode, hidden, apiText)
	}

	// A mutual friendship grants access to the friends-and-clanmates setting.
	if _, err := st.DB().ExecContext(ctx, `
		INSERT INTO friends (account_id, friend_account_id, created_at)
		VALUES (?, ?, 1800000000), (?, ?, 1800000000)`,
		aliceAuth.Account.ID, bobAuth.Account.ID, bobAuth.Account.ID, aliceAuth.Account.ID); err != nil {
		t.Fatal(err)
	}
	resp = get(t, bobClient, base+"/player/Alice")
	friendPage := body(t, resp)
	if !strings.Contains(friendPage, "Joined ") || !strings.Contains(friendPage, "she/her") ||
		strings.Contains(friendPage, "This profile is private") {
		t.Fatalf("friend cannot see profile: %d %s", resp.StatusCode, friendPage)
	}
	avatarResp = get(t, bobClient, base+"/avatars/Alice")
	body(t, avatarResp)
	if avatarResp.StatusCode != http.StatusOK {
		t.Fatalf("friend avatar status %d, want 200", avatarResp.StatusCode)
	}

	// Private is stricter than friendship; the owner retains access to their own details.
	if err := st.SetProfilePrivacy(ctx, aliceAuth.Account.ID, store.PrivacyPrivate); err != nil {
		t.Fatal(err)
	}
	resp = get(t, bobClient, base+"/player/Alice")
	if page := body(t, resp); !strings.Contains(page, "This profile is private") || strings.Contains(page, "Joined ") {
		t.Fatalf("private profile visible to friend: %s", page)
	}
	if resp.Header.Get("Cache-Control") != "private, no-store" {
		t.Errorf("private profile cache policy = %q", resp.Header.Get("Cache-Control"))
	}
	avatarResp = get(t, bobClient, base+"/avatars/Alice")
	body(t, avatarResp)
	if avatarResp.StatusCode != http.StatusNotFound {
		t.Fatalf("private avatar visible to friend: %d", avatarResp.StatusCode)
	}
	socialReq, err := http.NewRequest(http.MethodGet, base+"/api/social", nil)
	if err != nil {
		t.Fatal(err)
	}
	socialReq.Header.Set("Authorization", "Bearer "+bobAuth.Token)
	socialResp, err := ts.Client().Do(socialReq)
	if err != nil {
		t.Fatal(err)
	}
	socialText := body(t, socialResp)
	if strings.Contains(socialText, "/avatars/Alice") || strings.Contains(socialText, `"faction":"communists"`) {
		t.Fatalf("private social fields leaked through /api/social: %s", socialText)
	}
	resp = get(t, aliceClient, base+"/player/Alice")
	ownPage := body(t, resp)
	if !strings.Contains(ownPage, "Joined ") || strings.Contains(ownPage, "This profile is private") {
		t.Fatalf("owner cannot see private profile: %s", ownPage)
	}
}
