package store

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"path/filepath"
	"strings"
	"testing"
)

func testAvatarPNG(t *testing.T) []byte {
	t.Helper()
	// PNG signature plus a small fake body: enough for content sniffing and round trips.
	return append([]byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'}, []byte("fake png body")...)
}

func testAvatarJPEG() []byte {
	return append([]byte{0xff, 0xd8, 0xff, 0xe0}, []byte("fake jpeg body")...)
}

func testAvatarWebP() []byte {
	return append([]byte("RIFF\x00\x00\x00\x00WEBPVP8 "), []byte("fake webp body")...)
}

func TestProfileSaveValidationAndClanLock(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	now := int64(1_800_000_000)
	alice, err := st.CreateAccount(ctx, "Alice", "hash", now)
	if err != nil {
		t.Fatal(err)
	}
	bob, err := st.CreateAccount(ctx, "Bob", "hash", now)
	if err != nil {
		t.Fatal(err)
	}
	mustProfile := func(a Account, faction, gender, hobbies string, at int64) {
		t.Helper()
		if err := st.SaveProfile(ctx, a.ID, faction, gender, hobbies, at); err != nil {
			t.Fatalf("SaveProfile %s: %v", a.Username, err)
		}
	}

	// A new account has no profile row; every field reads as its default.
	got, err := st.ProfileDetailsFor(ctx, alice.ID)
	if err != nil {
		t.Fatal(err)
	}
	if got != (ProfileDetails{Privacy: PrivacyPublic}) {
		t.Fatalf("default profile: %+v", got)
	}
	if _, err := st.ProfileDetailsFor(ctx, 999); !errors.Is(err, ErrNotFound) {
		t.Fatalf("missing account profile: %v", err)
	}

	// Faction, gender and hobbies are validated.
	if err := st.SaveProfile(ctx, alice.ID, "monarchists", "", "", now); !errors.Is(err, ErrInvalidFaction) {
		t.Fatalf("invalid faction: %v", err)
	}
	if err := st.SaveProfile(ctx, alice.ID, "", strings.Repeat("a", MaxGenderLength+1), "", now); !errors.Is(err, ErrGenderTooLong) {
		t.Fatalf("long gender: %v", err)
	}
	if err := st.SaveProfile(ctx, alice.ID, "", "", strings.Repeat("b", MaxHobbiesLength+1), now); !errors.Is(err, ErrHobbiesTooLong) {
		t.Fatalf("long hobbies: %v", err)
	}
	if got, err := st.ProfileDetailsFor(ctx, alice.ID); err != nil || got != (ProfileDetails{Privacy: PrivacyPublic}) {
		t.Fatalf("failed saves wrote a profile: %+v %v", got, err)
	}

	// The limits count Unicode code points, not bytes: 40 and 200 two-byte runes fit.
	if err := st.SaveProfile(ctx, alice.ID, "", strings.Repeat("é", MaxGenderLength), strings.Repeat("ü", MaxHobbiesLength), now); err != nil {
		t.Fatalf("max-length unicode profile: %v", err)
	}
	// Save normalises faction case/whitespace and trims the text; an upsert keeps one row.
	if err := st.SaveProfile(ctx, alice.ID, " Communists ", "  she/her  ", "  gathers, music  ", now+5); err != nil {
		t.Fatal(err)
	}
	got, err = st.ProfileDetailsFor(ctx, alice.ID)
	if err != nil {
		t.Fatal(err)
	}
	want := ProfileDetails{Faction: FactionCommunists, Gender: "she/her", Hobbies: "gathers, music", Privacy: PrivacyPublic, UpdatedAt: now + 5}
	if got != want {
		t.Fatalf("profile: got %+v want %+v", got, want)
	}
	var profileRows int
	if err := st.DB().QueryRowContext(ctx, `SELECT COUNT(*) FROM account_profiles WHERE account_id = ?`, alice.ID).Scan(&profileRows); err != nil || profileRows != 1 {
		t.Fatalf("profile rows: %d %v", profileRows, err)
	}
	// Empty values are allowed.
	if err := st.SaveProfile(ctx, bob.ID, "", "", "", now); err != nil {
		t.Fatal(err)
	}
	got, err = st.ProfileDetailsFor(ctx, bob.ID)
	if err != nil || got != (ProfileDetails{Privacy: PrivacyPublic, UpdatedAt: now}) {
		t.Fatalf("empty profile: %+v %v", got, err)
	}

	// A clan member is locked to the clan's faction until they leave.
	mustProfile(bob, FactionCommunists, "", "", now)
	if _, err := st.CreateClan(ctx, alice.ID, "Red Star", "RS", now); err != nil {
		t.Fatal(err)
	}
	if err := st.SaveProfile(ctx, alice.ID, FactionFascists, "", "", now+1); !errors.Is(err, ErrClanFactionLocked) {
		t.Fatalf("faction change in clan: %v", err)
	}
	if err := st.SaveProfile(ctx, alice.ID, "", "", "", now+1); !errors.Is(err, ErrClanFactionLocked) {
		t.Fatalf("clearing faction in clan: %v", err)
	}
	// Editing the rest of the profile while keeping the faction is fine.
	if err := st.SaveProfile(ctx, alice.ID, FactionCommunists, "they/them", "gathers", now+2); err != nil {
		t.Fatalf("same-faction edit: %v", err)
	}
	// A member is locked too, and unlocked after leaving; the owner after disbanding.
	if _, err := st.JoinClan(ctx, bob.ID, "RS", now); err != nil {
		t.Fatal(err)
	}
	if err := st.SaveProfile(ctx, bob.ID, FactionFascists, "", "", now+3); !errors.Is(err, ErrClanFactionLocked) {
		t.Fatalf("member faction change: %v", err)
	}
	if err := st.LeaveClan(ctx, bob.ID); err != nil {
		t.Fatal(err)
	}
	if err := st.SaveProfile(ctx, bob.ID, FactionFascists, "", "", now+4); err != nil {
		t.Fatalf("faction change after leaving: %v", err)
	}
	if err := st.DisbandClan(ctx, alice.ID); err != nil {
		t.Fatal(err)
	}
	if err := st.SaveProfile(ctx, alice.ID, FactionFascists, "", "", now+5); err != nil {
		t.Fatalf("faction change after disband: %v", err)
	}

	// The public profile carries the flat fields and a null clan.
	profile, err := st.ProfileByID(ctx, alice.ID)
	if err != nil {
		t.Fatal(err)
	}
	if profile.Faction != FactionFascists || profile.Gender != "" || profile.Hobbies != "" || profile.UpdatedAt != now+5 || profile.AvatarURL != "" || profile.Clan != nil {
		t.Fatalf("profile social fields: %+v clan=%+v", profile.ProfileDetails, profile.Clan)
	}
	raw, err := json.Marshal(profile)
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{
		`"faction":"fascists","gender":"","hobbies":"","avatar_url":"","privacy":"public","updated_at":1800000005`,
		`"clan":null`,
	} {
		if !strings.Contains(string(raw), want) {
			t.Fatalf("profile JSON missing %q: %s", want, raw)
		}
	}
}

func TestProfilePrivacyAccessAndPersistence(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	now := int64(1_800_000_000)
	create := func(name string) Account {
		t.Helper()
		account, err := st.CreateAccount(ctx, name, "hash", now)
		if err != nil {
			t.Fatal(err)
		}
		return account
	}
	alice, bob, carol := create("Alice"), create("Bob"), create("Carol")
	check := func(viewerID, targetID int64, want bool) {
		t.Helper()
		got, err := st.CanViewProfile(ctx, viewerID, targetID)
		if err != nil || got != want {
			t.Fatalf("CanViewProfile(%d, %d) = %v, %v; want %v", viewerID, targetID, got, err, want)
		}
	}

	check(0, alice.ID, true)
	if err := st.SaveProfileWithPrivacy(ctx, alice.ID, "", "", "", PrivacyFriends, now); err != nil {
		t.Fatal(err)
	}
	check(0, alice.ID, false)
	check(bob.ID, alice.ID, false)
	check(alice.ID, alice.ID, true)

	if _, err := st.SendFriendRequest(ctx, bob.ID, alice.ID, now+1); err != nil {
		t.Fatal(err)
	}
	if err := st.AcceptFriendRequest(ctx, alice.ID, bob.ID, now+2); err != nil {
		t.Fatal(err)
	}
	check(bob.ID, alice.ID, true)
	check(carol.ID, alice.ID, false)

	for _, account := range []Account{alice, carol} {
		if err := st.SaveProfile(ctx, account.ID, FactionCommunists, "", "", now+3); err != nil {
			t.Fatal(err)
		}
	}
	clan, err := st.CreateClan(ctx, alice.ID, "Private Clan", "PC", now+4)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := st.JoinClan(ctx, carol.ID, clan.Tag, now+5); err != nil {
		t.Fatal(err)
	}
	check(carol.ID, alice.ID, true)

	if err := st.SetProfilePrivacy(ctx, alice.ID, PrivacyPrivate); err != nil {
		t.Fatal(err)
	}
	check(bob.ID, alice.ID, false)
	check(carol.ID, alice.ID, false)
	check(alice.ID, alice.ID, true)
	if err := st.SaveProfile(ctx, alice.ID, FactionCommunists, "she/her", "", now+6); err != nil {
		t.Fatal(err)
	}
	details, err := st.ProfileDetailsFor(ctx, alice.ID)
	if err != nil || details.Privacy != PrivacyPrivate || details.Gender != "she/her" {
		t.Fatalf("ordinary profile save changed visibility: %+v %v", details, err)
	}
	if err := st.SaveProfileWithPrivacy(ctx, alice.ID, "", "", "", "friends-only", now+7); !errors.Is(err, ErrInvalidPrivacy) {
		t.Fatalf("invalid privacy setting: %v", err)
	}
	details, err = st.ProfileDetailsFor(ctx, alice.ID)
	if err != nil || details.Privacy != PrivacyPrivate {
		t.Fatalf("invalid privacy changed stored visibility: %+v %v", details, err)
	}
}

func TestProfilePrivacyColumnUpgradeDefaultsPublic(t *testing.T) {
	path := filepath.Join(t.TempDir(), "legacy-profile.db")
	st, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	account, err := st.CreateAccount(ctx, "Legacy", "hash", 1_800_000_000)
	if err != nil {
		st.Close()
		t.Fatal(err)
	}
	if err := st.SaveProfile(ctx, account.ID, FactionCommunists, "they/them", "gathers", 1_800_000_001); err != nil {
		st.Close()
		t.Fatal(err)
	}
	if _, err := st.DB().ExecContext(ctx, `ALTER TABLE account_profiles DROP COLUMN privacy_level`); err != nil {
		st.Close()
		t.Fatal(err)
	}
	if err := st.Close(); err != nil {
		t.Fatal(err)
	}
	st, err = Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	details, err := st.ProfileDetailsFor(ctx, account.ID)
	if err != nil || details.Privacy != PrivacyPublic || details.Faction != FactionCommunists ||
		details.Gender != "they/them" || details.Hobbies != "gathers" {
		t.Fatalf("upgraded existing profile: %+v %v", details, err)
	}

	var privacy string
	if err := st.DB().QueryRowContext(ctx, `SELECT privacy_level FROM account_profiles WHERE account_id = ?`, account.ID).Scan(&privacy); err != nil || privacy != PrivacyPublic {
		t.Fatalf("upgraded stored privacy = %q, %v", privacy, err)
	}
}

func TestAvatarStorage(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	now := int64(1_800_000_000)
	alice, err := st.CreateAccount(ctx, "Alice", "hash", now)
	if err != nil {
		t.Fatal(err)
	}
	bob, err := st.CreateAccount(ctx, "Bob", "hash", now)
	if err != nil {
		t.Fatal(err)
	}
	png := testAvatarPNG(t)
	jpeg := testAvatarJPEG()
	webp := testAvatarWebP()

	// Default: no avatar, empty URL.
	details, err := st.ProfileDetailsFor(ctx, alice.ID)
	if err != nil || details.AvatarURL != "" {
		t.Fatalf("default avatar URL: %q %v", details.AvatarURL, err)
	}
	if _, err := st.AvatarByUsername(ctx, "Alice"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("missing avatar: %v", err)
	}

	// Content is sniffed: plain text, HTML and empty uploads are rejected.
	for name, data := range map[string][]byte{
		"text":  []byte("hello, not an image"),
		"html":  []byte("<html><body>x</body></html>"),
		"empty": nil,
	} {
		if _, err := ValidateAvatar(data); !errors.Is(err, ErrAvatarType) {
			t.Fatalf("%s avatar accepted: %v", name, err)
		}
	}
	if err := st.SetAvatar(ctx, alice.ID, []byte("not an image"), now); !errors.Is(err, ErrAvatarType) {
		t.Fatalf("SetAvatar text: %v", err)
	}
	// 512 KiB is the limit: one byte more is refused, exactly at the limit is accepted.
	tooBig := make([]byte, MaxAvatarBytes+1)
	copy(tooBig, []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'})
	if _, err := ValidateAvatar(tooBig); !errors.Is(err, ErrAvatarTooLarge) {
		t.Fatalf("oversized ValidateAvatar: %v", err)
	}
	if err := st.SetAvatar(ctx, alice.ID, tooBig, now); !errors.Is(err, ErrAvatarTooLarge) {
		t.Fatalf("oversized SetAvatar: %v", err)
	}
	atLimit := make([]byte, MaxAvatarBytes)
	copy(atLimit, []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'})
	if err := st.SetAvatar(ctx, bob.ID, atLimit, now); err != nil {
		t.Fatalf("avatar at the size limit: %v", err)
	}

	// PNG is stored with the detected type and its bytes intact, URL versioned by updated_at.
	if err := st.SetAvatar(ctx, alice.ID, png, now); err != nil {
		t.Fatal(err)
	}
	av, err := st.AvatarByUsername(ctx, "alice") // usernames are case-insensitive
	if err != nil || av.MIME != "image/png" || string(av.Data) != string(png) || av.UpdatedAt != now {
		t.Fatalf("stored png: %+v %v", av, err)
	}
	details, err = st.ProfileDetailsFor(ctx, alice.ID)
	if err != nil || details.AvatarURL != "/avatars/Alice?v=1800000000" {
		t.Fatalf("avatar URL: %q %v", details.AvatarURL, err)
	}

	// JPEG replaces the avatar; a same-second upload bumps updated_at so the URL changes.
	if err := st.SetAvatar(ctx, alice.ID, jpeg, now); err != nil {
		t.Fatal(err)
	}
	av, err = st.AvatarByUsername(ctx, "Alice")
	if err != nil || av.MIME != "image/jpeg" || string(av.Data) != string(jpeg) || av.UpdatedAt != now+1 {
		t.Fatalf("replaced jpeg: %+v %v", av, err)
	}
	details, err = st.ProfileDetailsFor(ctx, alice.ID)
	if err != nil || details.AvatarURL != "/avatars/Alice?v=1800000001" {
		t.Fatalf("bumped avatar URL: %q %v", details.AvatarURL, err)
	}
	// WebP works too.
	if err := st.SetAvatar(ctx, alice.ID, webp, now+10); err != nil {
		t.Fatal(err)
	}
	av, err = st.AvatarByUsername(ctx, "Alice")
	if err != nil || av.MIME != "image/webp" || string(av.Data) != string(webp) || av.UpdatedAt != now+10 {
		t.Fatalf("webp: %+v %v", av, err)
	}

	// Removing clears the avatar and the URL, and is idempotent.
	if err := st.RemoveAvatar(ctx, alice.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := st.AvatarByUsername(ctx, "Alice"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("avatar after remove: %v", err)
	}
	details, err = st.ProfileDetailsFor(ctx, alice.ID)
	if err != nil || details.AvatarURL != "" {
		t.Fatalf("avatar URL after remove: %q %v", details.AvatarURL, err)
	}
	if err := st.RemoveAvatar(ctx, alice.ID); err != nil {
		t.Fatalf("remove twice: %v", err)
	}

	// A rejected upload leaves the existing avatar alone.
	if err := st.SetAvatar(ctx, alice.ID, png, now+20); err != nil {
		t.Fatal(err)
	}
	if err := st.SetAvatar(ctx, alice.ID, tooBig, now+21); !errors.Is(err, ErrAvatarTooLarge) {
		t.Fatal(err)
	}
	if err := st.SetAvatar(ctx, alice.ID, []byte("nope"), now+22); !errors.Is(err, ErrAvatarType) {
		t.Fatal(err)
	}
	av, err = st.AvatarByUsername(ctx, "Alice")
	if err != nil || av.MIME != "image/png" || av.UpdatedAt != now+20 {
		t.Fatalf("avatar after failed uploads: %+v %v", av, err)
	}

	// Missing accounts are reported clearly.
	if err := st.SetAvatar(ctx, 999, png, now); !errors.Is(err, ErrNotFound) {
		t.Fatalf("avatar for missing account: %v", err)
	}
	if _, err := st.AvatarByUsername(ctx, "Nobody"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("avatar of missing account: %v", err)
	}
	// Bob's avatar is exactly at the limit and was snapped as PNG.
	av, err = st.AvatarByUsername(ctx, "Bob")
	if err != nil || av.MIME != "image/png" || len(av.Data) != MaxAvatarBytes || av.UpdatedAt != now {
		t.Fatalf("limit avatar: mime=%q len=%d at=%d err=%v", av.MIME, len(av.Data), av.UpdatedAt, err)
	}
}

func TestClanCreationJoinAndLifecycle(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	now := int64(1_800_000_000)
	mk := func(name, faction string) Account {
		t.Helper()
		a, err := st.CreateAccount(ctx, name, "hash", now)
		if err != nil {
			t.Fatal(err)
		}
		if err := st.SaveProfile(ctx, a.ID, faction, "", "", now); err != nil {
			t.Fatalf("profile for %s: %v", name, err)
		}
		return a
	}
	alice := mk("Alice", FactionCommunists)
	bob := mk("Bob", FactionCommunists)
	carol := mk("Carol", FactionFascists)
	dave := mk("Dave", FactionNone)
	erin := mk("Erin", FactionCommunists)
	frank := mk("Frank", FactionCommunists)

	// Name/tag validation.
	for _, tc := range []struct {
		name, tag string
		want      error
	}{
		{"ab", "RS", ErrInvalidClanName},
		{strings.Repeat("x", 33), "RS", ErrInvalidClanName},
		{"Bad\nName", "RS", ErrInvalidClanName},
		{"Red Star", "R", ErrInvalidClanTag},
		{"Red Star", "ABCDEFG", ErrInvalidClanTag},
		{"Red Star", "R\nS", ErrInvalidClanTag},
	} {
		if _, err := st.CreateClan(ctx, alice.ID, tc.name, tc.tag, now); !errors.Is(err, tc.want) {
			t.Fatalf("CreateClan(%q, %q): got %v, want %v", tc.name, tc.tag, err, tc.want)
		}
	}
	// A player without a faction cannot create a clan; a missing account is not found.
	if _, err := st.CreateClan(ctx, dave.ID, "Red Star", "RS", now); !errors.Is(err, ErrClanFactionRequired) {
		t.Fatalf("clan without faction: %v", err)
	}
	if _, err := st.CreateClan(ctx, 999, "Red Star", "RS", now); !errors.Is(err, ErrNotFound) {
		t.Fatalf("clan for missing account: %v", err)
	}

	// The creator becomes owner and first member; the tag is upper-cased and trimmed.
	clan, err := st.CreateClan(ctx, alice.ID, " Red Star ", "rs", now+1)
	if err != nil {
		t.Fatal(err)
	}
	if clan.ID == 0 || clan.Name != "Red Star" || clan.Tag != "RS" || clan.Faction != FactionCommunists ||
		clan.Role != ClanRoleOwner || clan.OwnerID != alice.ID || clan.CreatedAt != now+1 || clan.Members != 1 {
		t.Fatalf("created clan: %+v", clan)
	}
	own, err := st.ClanForAccount(ctx, alice.ID)
	if err != nil || own == nil {
		t.Fatalf("own clan: %+v %v", own, err)
	}
	if own.Role != ClanRoleOwner || own.Members != 1 || len(own.Roster) != 1 ||
		own.Roster[0].AccountID != alice.ID || own.Roster[0].Username != "Alice" ||
		own.Roster[0].Role != ClanRoleOwner || own.Roster[0].JoinedAt != now+1 {
		t.Fatalf("own clan roster: %+v", own)
	}
	// One clan per account and case-insensitive uniqueness.
	if _, err := st.CreateClan(ctx, alice.ID, "Other", "OT", now+2); !errors.Is(err, ErrAlreadyInClan) {
		t.Fatalf("second clan for owner: %v", err)
	}
	if _, err := st.CreateClan(ctx, bob.ID, "red star", "XX", now+2); !errors.Is(err, ErrClanNameTaken) {
		t.Fatalf("duplicate name: %v", err)
	}
	if _, err := st.CreateClan(ctx, bob.ID, "Other", "rs", now+2); !errors.Is(err, ErrClanTagTaken) {
		t.Fatalf("duplicate tag: %v", err)
	}
	if _, err := st.CreateClan(ctx, bob.ID, "Blue Star", "BS", now+3); err != nil {
		t.Fatal(err)
	}
	clans, err := st.Clans(ctx)
	if err != nil || len(clans) != 2 || clans[0].Name != "Blue Star" || clans[1].Name != "Red Star" ||
		clans[0].Members != 1 || clans[1].Members != 1 {
		t.Fatalf("clan list: %+v %v", clans, err)
	}
	if clans[0].Role != "" || clans[0].Roster != nil {
		t.Fatalf("public clan list leaked role/roster: %+v", clans[0])
	}

	// Only players of the clan's faction may join, and only one clan at a time.
	if _, err := st.JoinClan(ctx, carol.ID, "RS", now+4); !errors.Is(err, ErrClanFactionMismatch) {
		t.Fatalf("wrong faction join: %v", err)
	}
	if _, err := st.JoinClan(ctx, dave.ID, "RS", now+4); !errors.Is(err, ErrClanFactionRequired) {
		t.Fatalf("join without faction: %v", err)
	}
	if _, err := st.JoinClan(ctx, bob.ID, "RS", now+4); !errors.Is(err, ErrAlreadyInClan) {
		t.Fatalf("join while in another clan: %v", err)
	}
	if _, err := st.JoinClan(ctx, carol.ID, "NOPE", now+4); !errors.Is(err, ErrClanNotFound) {
		t.Fatalf("unknown clan: %v", err)
	}
	if _, err := st.JoinClan(ctx, carol.ID, "   ", now+4); !errors.Is(err, ErrClanNotFound) {
		t.Fatalf("blank clan: %v", err)
	}

	// Join by tag (mixed case) and by name (mixed case); the roster puts the owner first.
	joined, err := st.JoinClan(ctx, erin.ID, "rs", now+5)
	if err != nil || joined.Role != ClanRoleMember || joined.Members != 2 || joined.Tag != "RS" {
		t.Fatalf("join by tag: %+v %v", joined, err)
	}
	if _, err := st.JoinClan(ctx, frank.ID, "red star", now+6); err != nil {
		t.Fatalf("join by name: %v", err)
	}
	own, err = st.ClanForAccount(ctx, alice.ID)
	if err != nil || own == nil || own.Members != 3 || len(own.Roster) != 3 {
		t.Fatalf("roster after joins: %+v %v", own, err)
	}
	wantRoster := []string{"Alice", "Erin", "Frank"}
	for i, want := range wantRoster {
		if own.Roster[i].Username != want {
			t.Fatalf("roster[%d]: got %q want %q (%+v)", i, own.Roster[i].Username, want, own.Roster)
		}
	}
	if own.Roster[0].Role != ClanRoleOwner || own.Roster[1].Role != ClanRoleMember || own.Roster[2].Role != ClanRoleMember {
		t.Fatalf("roster roles: %+v", own.Roster)
	}
	erinClan, err := st.ClanForAccount(ctx, erin.ID)
	if err != nil || erinClan == nil || erinClan.Role != ClanRoleMember || erinClan.Members != 3 {
		t.Fatalf("member's clan: %+v %v", erinClan, err)
	}

	// The profile includes the clan (name, tag, role, faction) while the player is in one.
	profile, err := st.ProfileByID(ctx, alice.ID)
	if err != nil || profile.Clan == nil {
		t.Fatalf("profile clan: %+v %v", profile.Clan, err)
	}
	if profile.Clan.Name != "Red Star" || profile.Clan.Tag != "RS" || profile.Clan.Role != ClanRoleOwner ||
		profile.Clan.Faction != FactionCommunists || profile.Clan.Members != 3 {
		t.Fatalf("profile clan fields: %+v", profile.Clan)
	}
	raw, err := json.Marshal(profile)
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{`"clan":{"id":`, `"name":"Red Star"`, `"tag":"RS"`, `"role":"owner"`, `"faction":"communists"`} {
		if !strings.Contains(string(raw), want) {
			t.Fatalf("profile JSON missing %q: %s", want, raw)
		}
	}

	// Leaving: the owner cannot leave, members can, non-members get a clear error.
	if err := st.LeaveClan(ctx, bob.ID); !errors.Is(err, ErrOwnerCannotLeave) {
		t.Fatalf("owner leave: %v", err)
	}
	if err := st.LeaveClan(ctx, erin.ID); err != nil {
		t.Fatal(err)
	}
	if c, err := st.ClanForAccount(ctx, erin.ID); err != nil || c != nil {
		t.Fatalf("clan after leaving: %+v %v", c, err)
	}
	if err := st.LeaveClan(ctx, erin.ID); !errors.Is(err, ErrNotInClan) {
		t.Fatalf("leave twice: %v", err)
	}
	if err := st.LeaveClan(ctx, carol.ID); !errors.Is(err, ErrNotInClan) {
		t.Fatalf("non-member leave: %v", err)
	}
	if err := st.DisbandClan(ctx, carol.ID); !errors.Is(err, ErrNotInClan) {
		t.Fatalf("non-member disband: %v", err)
	}

	// Disband: only the owner may do it; it removes everyone's membership.
	if _, err := st.JoinClan(ctx, erin.ID, "RS", now+7); err != nil {
		t.Fatal(err)
	}
	if err := st.DisbandClan(ctx, erin.ID); !errors.Is(err, ErrNotClanOwner) {
		t.Fatalf("member disband: %v", err)
	}
	if err := st.DisbandClan(ctx, alice.ID); err != nil {
		t.Fatal(err)
	}
	for _, a := range []Account{alice, erin, frank} {
		if c, err := st.ClanForAccount(ctx, a.ID); err != nil || c != nil {
			t.Fatalf("clan after disband for %s: %+v %v", a.Username, c, err)
		}
	}
	clans, err = st.Clans(ctx)
	if err != nil || len(clans) != 1 || clans[0].Name != "Blue Star" {
		t.Fatalf("clans after disband: %+v %v", clans, err)
	}
	if err := st.DisbandClan(ctx, bob.ID); err != nil {
		t.Fatal(err)
	}
	if clans, err = st.Clans(ctx); err != nil || len(clans) != 0 {
		t.Fatalf("clans after last disband: %+v %v", clans, err)
	}
}

func TestClanCapacity(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	now := int64(1_800_000_000)
	owner, err := st.CreateAccount(ctx, "Owner", "hash", now)
	if err != nil {
		t.Fatal(err)
	}
	if err := st.SaveProfile(ctx, owner.ID, FactionCommunists, "", "", now); err != nil {
		t.Fatal(err)
	}
	members := make([]Account, 0, 12)
	for i := 0; i < 12; i++ {
		a, err := st.CreateAccount(ctx, fmt.Sprintf("Member%02d", i+1), "hash", now)
		if err != nil {
			t.Fatal(err)
		}
		if err := st.SaveProfile(ctx, a.ID, FactionCommunists, "", "", now); err != nil {
			t.Fatal(err)
		}
		members = append(members, a)
	}
	if _, err := st.CreateClan(ctx, owner.ID, "Full House", "FH", now); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < MaxClanMembers-1; i++ {
		if _, err := st.JoinClan(ctx, members[i].ID, "FH", now+int64(i)); err != nil {
			t.Fatalf("join %d: %v", i, err)
		}
	}
	own, err := st.ClanForAccount(ctx, owner.ID)
	if err != nil || own == nil || own.Members != MaxClanMembers || len(own.Roster) != MaxClanMembers {
		t.Fatalf("full clan: %+v %v", own, err)
	}
	// The thirteenth player is turned away.
	if _, err := st.JoinClan(ctx, members[11].ID, "FH", now+20); !errors.Is(err, ErrClanFull) {
		t.Fatalf("over capacity: %v", err)
	}
	if c, err := st.ClanForAccount(ctx, members[11].ID); err != nil || c != nil {
		t.Fatalf("rejected player joined: %+v %v", c, err)
	}
	// A member leaving makes room for them.
	if err := st.LeaveClan(ctx, members[0].ID); err != nil {
		t.Fatal(err)
	}
	if _, err := st.JoinClan(ctx, members[11].ID, "FH", now+21); err != nil {
		t.Fatalf("join after a slot opened: %v", err)
	}
	own, err = st.ClanForAccount(ctx, owner.ID)
	if err != nil || own.Members != MaxClanMembers || len(own.Roster) != MaxClanMembers {
		t.Fatalf("members after refill: %+v %v", own, err)
	}
}

func TestFriendsLifecycle(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	now := int64(1_800_000_000)
	mk := func(name, faction string) Account {
		t.Helper()
		a, err := st.CreateAccount(ctx, name, "hash", now)
		if err != nil {
			t.Fatal(err)
		}
		if err := st.SaveProfile(ctx, a.ID, faction, "", "", now); err != nil {
			t.Fatalf("profile for %s: %v", name, err)
		}
		return a
	}
	alice := mk("Alice", FactionCommunists)
	bob := mk("Bob", FactionFascists) // cross-faction friendships are allowed
	carol := mk("Carol", FactionNone)
	dave := mk("Dave", FactionNone)
	if err := st.SetAvatar(ctx, bob.ID, testAvatarPNG(t), now+1); err != nil {
		t.Fatal(err)
	}

	// Self requests and unknown targets are refused.
	if _, err := st.SendFriendRequest(ctx, alice.ID, alice.ID, now); !errors.Is(err, ErrCannotFriendSelf) {
		t.Fatalf("self request: %v", err)
	}
	if _, err := st.SendFriendRequest(ctx, alice.ID, 999, now); !errors.Is(err, ErrPlayerNotFound) {
		t.Fatalf("unknown target: %v", err)
	}

	// Send: a pending row visible as outgoing to the sender and incoming to the target.
	out, err := st.SendFriendRequest(ctx, alice.ID, bob.ID, now+10)
	if err != nil || out != FriendRequestSent {
		t.Fatalf("send: %v %v", out, err)
	}
	if friends, err := st.Friends(ctx, alice.ID); err != nil || len(friends) != 0 {
		t.Fatalf("friends after sending: %+v %v", friends, err)
	}
	incoming, err := st.IncomingFriendRequests(ctx, bob.ID)
	if err != nil || len(incoming) != 1 {
		t.Fatalf("incoming: %+v %v", incoming, err)
	}
	if incoming[0].AccountID != alice.ID || incoming[0].Username != "Alice" ||
		incoming[0].Faction != FactionCommunists || incoming[0].AvatarURL != "" || incoming[0].CreatedAt != now+10 {
		t.Fatalf("incoming request: %+v", incoming[0])
	}
	outgoing, err := st.OutgoingFriendRequests(ctx, alice.ID)
	if err != nil || len(outgoing) != 1 {
		t.Fatalf("outgoing: %+v %v", outgoing, err)
	}
	if outgoing[0].AccountID != bob.ID || outgoing[0].Username != "Bob" ||
		outgoing[0].Faction != FactionFascists || outgoing[0].AvatarURL != "/avatars/Bob?v=1800000001" || outgoing[0].CreatedAt != now+10 {
		t.Fatalf("outgoing request: %+v", outgoing[0])
	}
	// Empty lists are empty arrays, not nil.
	if empty, err := st.OutgoingFriendRequests(ctx, bob.ID); err != nil || empty == nil || len(empty) != 0 {
		t.Fatalf("empty outgoing: %#v %v", empty, err)
	}
	if empty, err := st.IncomingFriendRequests(ctx, alice.ID); err != nil || empty == nil || len(empty) != 0 {
		t.Fatalf("empty incoming: %#v %v", empty, err)
	}

	// A duplicate request is idempotent: still exactly one row.
	if out, err = st.SendFriendRequest(ctx, alice.ID, bob.ID, now+11); err != nil || out != FriendRequestAlreadySent {
		t.Fatalf("duplicate send: %v %v", out, err)
	}
	if incoming, err = st.IncomingFriendRequests(ctx, bob.ID); err != nil || len(incoming) != 1 {
		t.Fatalf("incoming after duplicate: %+v %v", incoming, err)
	}

	// Only the recipient can accept or decline.
	if err := st.AcceptFriendRequest(ctx, carol.ID, alice.ID, now+12); !errors.Is(err, ErrRequestNotFound) {
		t.Fatalf("wrong accepter: %v", err)
	}
	if err := st.DeclineFriendRequest(ctx, carol.ID, alice.ID); !errors.Is(err, ErrRequestNotFound) {
		t.Fatalf("wrong decliner: %v", err)
	}

	// Accept writes both rows with the same timestamp and removes the request.
	if err := st.AcceptFriendRequest(ctx, bob.ID, alice.ID, now+13); err != nil {
		t.Fatal(err)
	}
	for _, id := range []int64{alice.ID, bob.ID} {
		in, err := st.IncomingFriendRequests(ctx, id)
		if err != nil || len(in) != 0 {
			t.Fatalf("incoming after accept for %d: %+v %v", id, in, err)
		}
		ou, err := st.OutgoingFriendRequests(ctx, id)
		if err != nil || len(ou) != 0 {
			t.Fatalf("outgoing after accept for %d: %+v %v", id, ou, err)
		}
	}
	aliceFriends, err := st.Friends(ctx, alice.ID)
	if err != nil || len(aliceFriends) != 1 {
		t.Fatalf("alice friends: %+v %v", aliceFriends, err)
	}
	if aliceFriends[0].AccountID != bob.ID || aliceFriends[0].Username != "Bob" ||
		aliceFriends[0].Faction != FactionFascists || aliceFriends[0].AvatarURL != "/avatars/Bob?v=1800000001" ||
		aliceFriends[0].Since != now+13 {
		t.Fatalf("alice friend entry: %+v", aliceFriends[0])
	}
	bobFriends, err := st.Friends(ctx, bob.ID)
	if err != nil || len(bobFriends) != 1 || bobFriends[0].AccountID != alice.ID ||
		bobFriends[0].Username != "Alice" || bobFriends[0].Faction != FactionCommunists || bobFriends[0].Since != now+13 {
		t.Fatalf("bob friend entry: %+v %v", bobFriends, err)
	}
	var friendRows int
	if err := st.DB().QueryRowContext(ctx, `SELECT COUNT(*) FROM friends`).Scan(&friendRows); err != nil || friendRows != 2 {
		t.Fatalf("friendship rows: %d %v", friendRows, err)
	}
	// Accepting again is idempotent; sending when already friends adds nothing.
	if err := st.AcceptFriendRequest(ctx, bob.ID, alice.ID, now+14); err != nil {
		t.Fatalf("accept twice: %v", err)
	}
	if out, err = st.SendFriendRequest(ctx, alice.ID, bob.ID, now+15); err != nil || out != FriendRequestAlreadyFriends {
		t.Fatalf("send to friend: %v %v", out, err)
	}
	if err := st.DB().QueryRowContext(ctx, `SELECT COUNT(*) FROM friends`).Scan(&friendRows); err != nil || friendRows != 2 {
		t.Fatalf("friends rows after duplicate send: %d %v", friendRows, err)
	}
	if in, err := st.IncomingFriendRequests(ctx, bob.ID); err != nil || len(in) != 0 {
		t.Fatalf("requests after send to friend: %+v %v", in, err)
	}

	// A second friend sorts by username: Bob before Carol.
	if out, err = st.SendFriendRequest(ctx, alice.ID, carol.ID, now+16); err != nil || out != FriendRequestSent {
		t.Fatalf("alice->carol: %v %v", out, err)
	}
	if err := st.AcceptFriendRequest(ctx, carol.ID, alice.ID, now+17); err != nil {
		t.Fatal(err)
	}
	aliceFriends, err = st.Friends(ctx, alice.ID)
	if err != nil || len(aliceFriends) != 2 || aliceFriends[0].Username != "Bob" || aliceFriends[1].Username != "Carol" {
		t.Fatalf("friend order: %+v %v", aliceFriends, err)
	}

	// Decline removes the request without making friends.
	if out, err = st.SendFriendRequest(ctx, dave.ID, alice.ID, now+18); err != nil || out != FriendRequestSent {
		t.Fatalf("dave->alice: %v %v", out, err)
	}
	if err := st.DeclineFriendRequest(ctx, alice.ID, dave.ID); err != nil {
		t.Fatal(err)
	}
	if in, err := st.IncomingFriendRequests(ctx, alice.ID); err != nil || len(in) != 0 {
		t.Fatalf("incoming after decline: %+v %v", in, err)
	}
	if friends, err := st.Friends(ctx, dave.ID); err != nil || len(friends) != 0 {
		t.Fatalf("friends after decline: %+v %v", friends, err)
	}
	if err := st.DeclineFriendRequest(ctx, alice.ID, dave.ID); !errors.Is(err, ErrRequestNotFound) {
		t.Fatalf("decline twice: %v", err)
	}

	// Cancel removes an outgoing request before the target answers.
	if out, err = st.SendFriendRequest(ctx, dave.ID, bob.ID, now+19); err != nil || out != FriendRequestSent {
		t.Fatalf("dave->bob: %v %v", out, err)
	}
	if err := st.CancelFriendRequest(ctx, dave.ID, bob.ID); err != nil {
		t.Fatal(err)
	}
	if ou, err := st.OutgoingFriendRequests(ctx, dave.ID); err != nil || len(ou) != 0 {
		t.Fatalf("outgoing after cancel: %+v %v", ou, err)
	}
	if in, err := st.IncomingFriendRequests(ctx, bob.ID); err != nil || len(in) != 0 {
		t.Fatalf("incoming after cancel: %+v %v", in, err)
	}
	if err := st.CancelFriendRequest(ctx, dave.ID, bob.ID); !errors.Is(err, ErrRequestNotFound) {
		t.Fatalf("cancel twice: %v", err)
	}

	// Removing a friend deletes both directions and is idempotent.
	if err := st.RemoveFriend(ctx, alice.ID, bob.ID); err != nil {
		t.Fatal(err)
	}
	aliceFriends, err = st.Friends(ctx, alice.ID)
	if err != nil || len(aliceFriends) != 1 || aliceFriends[0].Username != "Carol" {
		t.Fatalf("alice friends after remove: %+v %v", aliceFriends, err)
	}
	if friends, err := st.Friends(ctx, bob.ID); err != nil || len(friends) != 0 {
		t.Fatalf("bob friends after remove: %+v %v", friends, err)
	}
	if err := st.DB().QueryRowContext(ctx, `SELECT COUNT(*) FROM friends`).Scan(&friendRows); err != nil || friendRows != 2 {
		t.Fatalf("friends rows after remove: %d %v", friendRows, err)
	}
	if err := st.RemoveFriend(ctx, alice.ID, bob.ID); err != nil {
		t.Fatalf("remove twice: %v", err)
	}
	if err := st.RemoveFriend(ctx, alice.ID, carol.ID); err != nil {
		t.Fatal(err)
	}
	if err := st.DB().QueryRowContext(ctx, `SELECT COUNT(*) FROM friends`).Scan(&friendRows); err != nil || friendRows != 0 {
		t.Fatalf("friends rows after removing all: %d %v", friendRows, err)
	}
}

func TestFriendRequestAutoAcceptAndStaleRequestCleanup(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	now := int64(1_800_000_000)
	alice, err := st.CreateAccount(ctx, "Alice", "hash", now)
	if err != nil {
		t.Fatal(err)
	}
	bob, err := st.CreateAccount(ctx, "Bob", "hash", now)
	if err != nil {
		t.Fatal(err)
	}
	carol, err := st.CreateAccount(ctx, "Carol", "hash", now)
	if err != nil {
		t.Fatal(err)
	}

	// Bob asks Alice; when Alice asks Bob back, the two become friends immediately.
	if out, err := st.SendFriendRequest(ctx, bob.ID, alice.ID, now+1); err != nil || out != FriendRequestSent {
		t.Fatalf("bob->alice: %v %v", out, err)
	}
	out, err := st.SendFriendRequest(ctx, alice.ID, bob.ID, now+2)
	if err != nil || out != FriendRequestAutoAccepted {
		t.Fatalf("reverse send: %v %v", out, err)
	}
	for _, id := range []int64{alice.ID, bob.ID} {
		friends, err := st.Friends(ctx, id)
		if err != nil || len(friends) != 1 {
			t.Fatalf("friends after auto-accept for %d: %+v %v", id, friends, err)
		}
		in, err := st.IncomingFriendRequests(ctx, id)
		if err != nil || len(in) != 0 {
			t.Fatalf("incoming after auto-accept for %d: %+v %v", id, in, err)
		}
		ou, err := st.OutgoingFriendRequests(ctx, id)
		if err != nil || len(ou) != 0 {
			t.Fatalf("outgoing after auto-accept for %d: %+v %v", id, ou, err)
		}
	}
	var rows int
	if err := st.DB().QueryRowContext(ctx, `SELECT COUNT(*) FROM friends WHERE created_at = ?`, now+2).Scan(&rows); err != nil || rows != 2 {
		t.Fatalf("auto-accept timestamps: %d %v", rows, err)
	}

	// Sending between existing friends reports the friendship and clears stale requests.
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO friends (account_id, friend_account_id, created_at) VALUES (?, ?, ?), (?, ?, ?)`,
		carol.ID, alice.ID, now+3, alice.ID, carol.ID, now+3); err != nil {
		t.Fatal(err)
	}
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO friend_requests (from_account_id, to_account_id, created_at) VALUES (?, ?, ?)`,
		carol.ID, alice.ID, now+3); err != nil {
		t.Fatal(err)
	}
	out, err = st.SendFriendRequest(ctx, carol.ID, alice.ID, now+4)
	if err != nil || out != FriendRequestAlreadyFriends {
		t.Fatalf("send with stale request: %v %v", out, err)
	}
	if in, err := st.IncomingFriendRequests(ctx, alice.ID); err != nil || len(in) != 0 {
		t.Fatalf("stale request not cleared: %+v %v", in, err)
	}
}

func TestSocialSchemaConstraints(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	now := int64(1_800_000_000)
	alice, err := st.CreateAccount(ctx, "Alice", "hash", now)
	if err != nil {
		t.Fatal(err)
	}
	bob, err := st.CreateAccount(ctx, "Bob", "hash", now)
	if err != nil {
		t.Fatal(err)
	}
	mustExec := func(sql string, args ...any) {
		t.Helper()
		if _, err := st.DB().ExecContext(ctx, sql, args...); err != nil {
			t.Fatalf("%s: %v", sql, err)
		}
	}

	// Faction checks.
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO account_profiles (account_id, faction) VALUES (?, 'monarchists')`, alice.ID); err == nil {
		t.Fatal("invalid profile faction accepted")
	}
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO account_profiles (account_id, faction) VALUES (999, 'communists')`); err == nil {
		t.Fatal("profile for a missing account accepted")
	}
	// No self friendships or self requests.
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO friends (account_id, friend_account_id, created_at) VALUES (?, ?, ?)`, alice.ID, alice.ID, now); err == nil {
		t.Fatal("self friendship accepted")
	}
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO friend_requests (from_account_id, to_account_id, created_at) VALUES (?, ?, ?)`, alice.ID, alice.ID, now); err == nil {
		t.Fatal("self friend request accepted")
	}
	// No rows for missing accounts.
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO friends (account_id, friend_account_id, created_at) VALUES (?, 999, ?)`, alice.ID, now); err == nil {
		t.Fatal("friendship with a missing account accepted")
	}
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO friend_requests (from_account_id, to_account_id, created_at) VALUES (?, 999, ?)`, alice.ID, now); err == nil {
		t.Fatal("request to a missing account accepted")
	}
	// Duplicate pending request rejected by the primary key.
	mustExec(`INSERT INTO friend_requests (from_account_id, to_account_id, created_at) VALUES (?, ?, ?)`, alice.ID, bob.ID, now)
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO friend_requests (from_account_id, to_account_id, created_at) VALUES (?, ?, ?)`, alice.ID, bob.ID, now+1); err == nil {
		t.Fatal("duplicate friend request accepted")
	}
	// Clan name/tag uniqueness is case-insensitive and one account joins at most one clan.
	mustExec(`INSERT INTO account_profiles (account_id, faction) VALUES (?, 'communists')`, alice.ID)
	mustExec(`INSERT INTO account_profiles (account_id, faction) VALUES (?, 'communists')`, bob.ID)
	mustExec(`INSERT INTO clans (id, name, tag, owner_account_id, faction, created_at) VALUES (1, 'Red Star', 'RS', ?, 'communists', ?), (2, 'Blue Star', 'BS', ?, 'communists', ?)`, alice.ID, now, bob.ID, now)
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO clans (name, tag, owner_account_id, faction, created_at) VALUES ('red star', 'XX', ?, 'communists', ?)`, alice.ID, now); err == nil {
		t.Fatal("case-insensitive duplicate clan name accepted")
	}
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO clans (name, tag, owner_account_id, faction, created_at) VALUES ('Other', 'rs', ?, 'communists', ?)`, alice.ID, now); err == nil {
		t.Fatal("case-insensitive duplicate clan tag accepted")
	}
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO clans (name, tag, owner_account_id, faction, created_at) VALUES ('Other', 'OT', ?, 'monarchists', ?)`, alice.ID, now); err == nil {
		t.Fatal("invalid clan faction accepted")
	}
	mustExec(`INSERT INTO clan_members (clan_id, account_id, role, joined_at) VALUES (1, ?, 'owner', ?)`, alice.ID, now)
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO clan_members (clan_id, account_id, role, joined_at) VALUES (2, ?, 'member', ?)`, alice.ID, now); err == nil {
		t.Fatal("account joined a second clan")
	}
	if _, err := st.DB().ExecContext(ctx, `INSERT INTO clan_members (clan_id, account_id, role, joined_at) VALUES (1, ?, 'captain', ?)`, bob.ID, now); err == nil {
		t.Fatal("invalid clan role accepted")
	}
	mustExec(`INSERT INTO clan_members (clan_id, account_id, role, joined_at) VALUES (1, ?, 'member', ?)`, bob.ID, now)

	// Deleting a clan removes its memberships.
	mustExec(`DELETE FROM clans WHERE id = 1`)
	var count int
	if err := st.DB().QueryRowContext(ctx, `SELECT COUNT(*) FROM clan_members WHERE clan_id = 1`).Scan(&count); err != nil || count != 0 {
		t.Fatalf("memberships after clan delete: %d %v", count, err)
	}

	// Deleting an account removes its profile, avatar, memberships and requests. Bob owns
	// Blue Star, and clans keep their owner reference, so the clan goes first.
	if err := st.SetAvatar(ctx, bob.ID, testAvatarPNG(t), now); err != nil {
		t.Fatal(err)
	}
	mustExec(`DELETE FROM clans WHERE id = 2`)
	mustExec(`DELETE FROM accounts WHERE id = ?`, bob.ID)
	for _, check := range []struct {
		query string
		args  []any
	}{
		{`SELECT COUNT(*) FROM account_profiles WHERE account_id = ?`, []any{bob.ID}},
		{`SELECT COUNT(*) FROM account_avatars WHERE account_id = ?`, []any{bob.ID}},
		{`SELECT COUNT(*) FROM friend_requests WHERE from_account_id = ? OR to_account_id = ?`, []any{bob.ID, bob.ID}},
		{`SELECT COUNT(*) FROM clan_members WHERE account_id = ?`, []any{bob.ID}},
	} {
		if err := st.DB().QueryRowContext(ctx, check.query, check.args...).Scan(&count); err != nil || count != 0 {
			t.Fatalf("%s = %d, %v", check.query, count, err)
		}
	}
}

func TestClanSpecialCharacterTags(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	now := int64(1_900_000_000)
	for i, tc := range []struct {
		username, name, tag string
	}{
		{"TagA", "Night Team \\", "nt \\"},
		{"TagB", "Angle <K>!", "> k <"},
		{"TagC", "Dash Clan", "r-s"},
	} {
		account, err := st.CreateAccount(ctx, tc.username, "hash", now)
		if err != nil {
			t.Fatal(err)
		}
		if err := st.SaveProfile(ctx, account.ID, FactionCommunists, "", "", now); err != nil {
			t.Fatal(err)
		}
		clan, err := st.CreateClan(ctx, account.ID, tc.name, tc.tag, now+int64(i))
		if err != nil {
			t.Fatalf("CreateClan(%q, %q): %v", tc.name, tc.tag, err)
		}
		wantTag := strings.ToUpper(tc.tag)
		if clan.Tag != wantTag || clan.Name != tc.name {
			t.Fatalf("special tag/name: got name=%q tag=%q, want name=%q tag=%q", clan.Name, clan.Tag, tc.name, wantTag)
		}
	}
}
