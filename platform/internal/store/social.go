package store

import (
	"context"
	"database/sql"
	"errors"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"
)

// Faction values a player can choose for their profile. A clan is tied to its owner's
// faction and only players of that faction may join it.
const (
	FactionNone       = ""
	FactionCommunists = "communists"
	FactionFascists   = "fascists"
)

const (
	PrivacyPublic  = "public"
	PrivacyFriends = "friends"
	PrivacyPrivate = "private"
)

// Profile limits. Lengths are counted in Unicode code points after trimming spaces.
const (
	MaxGenderLength  = 40
	MaxHobbiesLength = 200
	MaxAvatarBytes   = 512 << 10 // 512 KiB
)

// Clan rules.
const (
	MaxClanMembers = 12
	MinClanNameLen = 3
	MaxClanNameLen = 32
	MinClanTagLen  = 2
	MaxClanTagLen  = 6

	ClanRoleOwner  = "owner"
	ClanRoleMember = "member"
)

// ProfileDetails is the editable, public part of a player's profile. AvatarURL is empty
// when the account has no avatar; otherwise it is /avatars/{username}?v={updated_at} so
// a new upload is not hidden behind a cached copy.
type ProfileDetails struct {
	Faction   string `json:"faction"`
	Gender    string `json:"gender"`
	Hobbies   string `json:"hobbies"`
	AvatarURL string `json:"avatar_url"`
	Privacy   string `json:"privacy"`
	UpdatedAt int64  `json:"updated_at"`
}

// Avatar is one stored avatar image.
type Avatar struct {
	MIME      string
	Data      []byte
	UpdatedAt int64
}

// Clan is a player group tied to a faction. Role is the account's role when the clan is
// shown to a member, and Roster is filled for a member's own clan.
type Clan struct {
	ID        int64        `json:"id"`
	Name      string       `json:"name"`
	Tag       string       `json:"tag"`
	Faction   string       `json:"faction"`
	Role      string       `json:"role,omitempty"`
	OwnerID   int64        `json:"owner_account_id"`
	CreatedAt int64        `json:"created_at"`
	Members   int          `json:"members"`
	Roster    []ClanMember `json:"roster,omitempty"`
}

// ClanMember is one row of a clan's roster.
type ClanMember struct {
	AccountID int64  `json:"account_id"`
	Username  string `json:"username"`
	Role      string `json:"role"`
	JoinedAt  int64  `json:"joined_at"`
}

// Friend is one account on a player's friends list.
type Friend struct {
	AccountID int64  `json:"account_id"`
	Username  string `json:"username"`
	Faction   string `json:"faction"`
	AvatarURL string `json:"avatar_url"`
	Since     int64  `json:"since"`
}

// FriendRequest is one pending request, named from the other account's point of view:
// AccountID is the sender for incoming requests and the target for outgoing ones.
type FriendRequest struct {
	AccountID int64  `json:"account_id"`
	Username  string `json:"username"`
	Faction   string `json:"faction"`
	AvatarURL string `json:"avatar_url"`
	CreatedAt int64  `json:"created_at"`
}

// FriendRequestOutcome says what sending a friend request actually did.
type FriendRequestOutcome int

const (
	// FriendRequestSent: a new pending request was stored.
	FriendRequestSent FriendRequestOutcome = iota
	// FriendRequestAlreadySent: an identical pending request already existed.
	FriendRequestAlreadySent
	// FriendRequestAlreadyFriends: the two accounts were already friends.
	FriendRequestAlreadyFriends
	// FriendRequestAutoAccepted: the target had a pending request to the sender, so the
	// reverse request was accepted and the two are now friends.
	FriendRequestAutoAccepted
)

func avatarURL(username string, updatedAt int64) string {
	if updatedAt <= 0 || username == "" {
		return ""
	}
	return "/avatars/" + url.PathEscape(username) + "?v=" + strconv.FormatInt(updatedAt, 10)
}

// ProfileDetailsFor returns the editable profile fields and avatar URL for an account.
// An account with no profile row gets the defaults (empty faction, gender and hobbies).
func (s *Store) ProfileDetailsFor(ctx context.Context, accountID int64) (ProfileDetails, error) {
	var (
		username string
		p        ProfileDetails
		avatarAt int64
	)
	err := s.db.QueryRowContext(ctx, `
		SELECT a.username,
		       COALESCE(p.faction, ''), COALESCE(p.gender, ''),
		       COALESCE(p.hobbies, ''), COALESCE(p.privacy_level, 'public'), COALESCE(p.updated_at, 0),
		       COALESCE(av.updated_at, 0)
		FROM accounts a
		LEFT JOIN account_profiles p ON p.account_id = a.id
		LEFT JOIN account_avatars av ON av.account_id = a.id
		WHERE a.id = ?`, accountID).Scan(
		&username, &p.Faction, &p.Gender, &p.Hobbies, &p.Privacy, &p.UpdatedAt, &avatarAt)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return ProfileDetails{}, ErrNotFound
		}
		return ProfileDetails{}, err
	}
	p.AvatarURL = avatarURL(username, avatarAt)
	return p, nil
}

// SetProfilePrivacy stores who may see an account's stats and profile details.
func (s *Store) SetProfilePrivacy(ctx context.Context, accountID int64, privacy string) error {
	privacy = strings.ToLower(strings.TrimSpace(privacy))
	switch privacy {
	case PrivacyPublic, PrivacyFriends, PrivacyPrivate:
	default:
		return ErrInvalidPrivacy
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO account_profiles (account_id, privacy_level)
		VALUES (?, ?)
		ON CONFLICT(account_id) DO UPDATE SET privacy_level = excluded.privacy_level`,
		accountID, privacy)
	if isForeignKeyErr(err) {
		return ErrNotFound
	}
	return err
}

// CanViewProfile reports whether viewerID may see targetID's profile and statistics.
// A zero viewerID represents a guest.
func (s *Store) CanViewProfile(ctx context.Context, viewerID, targetID int64) (bool, error) {
	var privacy string
	var isSelf, isFriend, sameClan int
	err := s.db.QueryRowContext(ctx, `
		SELECT COALESCE(p.privacy_level, 'public'),
		       CASE WHEN a.id = ? THEN 1 ELSE 0 END,
		       CASE WHEN ? > 0 AND EXISTS (
		           SELECT 1 FROM friends f
		           WHERE f.account_id = ? AND f.friend_account_id = a.id
		       ) THEN 1 ELSE 0 END,
		       CASE WHEN ? > 0 AND EXISTS (
		           SELECT 1 FROM clan_members mine
		           JOIN clan_members target ON target.clan_id = mine.clan_id
		           WHERE mine.account_id = ? AND target.account_id = a.id
		       ) THEN 1 ELSE 0 END
		FROM accounts a
		LEFT JOIN account_profiles p ON p.account_id = a.id
		WHERE a.id = ?`, viewerID, viewerID, viewerID, viewerID, viewerID, targetID).
		Scan(&privacy, &isSelf, &isFriend, &sameClan)
	if errors.Is(err, sql.ErrNoRows) {
		return false, ErrNotFound
	}
	if err != nil {
		return false, err
	}
	switch privacy {
	case PrivacyPublic:
		return true, nil
	case PrivacyFriends:
		return isSelf != 0 || isFriend != 0 || sameClan != 0, nil
	case PrivacyPrivate:
		return isSelf != 0, nil
	default:
		return false, ErrInvalidPrivacy
	}
}

func normalizeFaction(faction string) (string, error) {
	f := strings.ToLower(strings.TrimSpace(faction))
	switch f {
	case FactionNone, FactionCommunists, FactionFascists:
		return f, nil
	}
	return "", ErrInvalidFaction
}

// SaveProfile validates and upserts an account's profile. A player in a clan cannot change
// faction (not even clear it) until they leave or disband the clan.
func (s *Store) SaveProfile(ctx context.Context, accountID int64, faction, gender, hobbies string, now int64) error {
	return s.saveProfile(ctx, accountID, faction, gender, hobbies, "", now)
}

// SaveProfileWithPrivacy atomically saves editable profile fields and their visibility.
func (s *Store) SaveProfileWithPrivacy(ctx context.Context, accountID int64, faction, gender, hobbies, privacy string, now int64) error {
	return s.saveProfile(ctx, accountID, faction, gender, hobbies, privacy, now)
}

func (s *Store) saveProfile(ctx context.Context, accountID int64, faction, gender, hobbies, privacy string, now int64) error {
	f, err := normalizeFaction(faction)
	if err != nil {
		return err
	}
	if privacy != "" {
		privacy = strings.ToLower(strings.TrimSpace(privacy))
		switch privacy {
		case PrivacyPublic, PrivacyFriends, PrivacyPrivate:
		default:
			return ErrInvalidPrivacy
		}
	}
	gender = strings.TrimSpace(gender)
	hobbies = strings.TrimSpace(hobbies)
	if utf8.RuneCountInString(gender) > MaxGenderLength {
		return ErrGenderTooLong
	}
	if utf8.RuneCountInString(hobbies) > MaxHobbiesLength {
		return ErrHobbiesTooLong
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	current, inClan, err := factionAndMembership(ctx, tx, accountID)
	if err != nil {
		return err
	}
	if inClan && f != current {
		return ErrClanFactionLocked
	}
	query := `
		INSERT INTO account_profiles (account_id, faction, gender, hobbies, updated_at)
		VALUES (?, ?, ?, ?, ?)
		ON CONFLICT(account_id) DO UPDATE SET
			faction = excluded.faction,
			gender = excluded.gender,
			hobbies = excluded.hobbies,
			updated_at = excluded.updated_at`
	args := []any{accountID, f, gender, hobbies, now}
	if privacy != "" {
		query = `
			INSERT INTO account_profiles (account_id, faction, gender, hobbies, privacy_level, updated_at)
			VALUES (?, ?, ?, ?, ?, ?)
			ON CONFLICT(account_id) DO UPDATE SET
				faction = excluded.faction,
				gender = excluded.gender,
				hobbies = excluded.hobbies,
				privacy_level = excluded.privacy_level,
				updated_at = excluded.updated_at`
		args = []any{accountID, f, gender, hobbies, privacy, now}
	}
	if _, err := tx.ExecContext(ctx, query, args...); err != nil {
		if isForeignKeyErr(err) {
			return ErrNotFound
		}
		return err
	}
	return tx.Commit()
}

// ValidateAvatar checks an uploaded avatar's size and sniffs its content type. Only PNG,
// JPEG and WebP data of at most 512 KiB is accepted; the client's claimed type is ignored.
func ValidateAvatar(data []byte) (string, error) {
	if len(data) > MaxAvatarBytes {
		return "", ErrAvatarTooLarge
	}
	if len(data) == 0 {
		return "", ErrAvatarType
	}
	switch mime := http.DetectContentType(data); mime {
	case "image/png", "image/jpeg", "image/webp":
		return mime, nil
	}
	return "", ErrAvatarType
}

// SetAvatar validates and upserts an account's avatar. The stored updated_at never goes
// backwards, and a same-second re-upload bumps it by one so the ?v= URL and ETag change.
func (s *Store) SetAvatar(ctx context.Context, accountID int64, data []byte, now int64) error {
	mime, err := ValidateAvatar(data)
	if err != nil {
		return err
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	exists, err := accountExists(ctx, tx, accountID)
	if err != nil {
		return err
	}
	if !exists {
		return ErrNotFound
	}
	var previous int64
	if err := tx.QueryRowContext(ctx, `
		SELECT COALESCE((SELECT updated_at FROM account_avatars WHERE account_id = ?), 0)`, accountID).Scan(&previous); err != nil {
		return err
	}
	stamp := now
	if previous >= stamp {
		stamp = previous + 1
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO account_avatars (account_id, mime, data, updated_at)
		VALUES (?, ?, ?, ?)
		ON CONFLICT(account_id) DO UPDATE SET
			mime = excluded.mime,
			data = excluded.data,
			updated_at = excluded.updated_at`,
		accountID, mime, data, stamp); err != nil {
		return err
	}
	return tx.Commit()
}

// RemoveAvatar removes an account's avatar. Removing one that does not exist is a no-op.
func (s *Store) RemoveAvatar(ctx context.Context, accountID int64) error {
	_, err := s.db.ExecContext(ctx, `DELETE FROM account_avatars WHERE account_id = ?`, accountID)
	return err
}

// AvatarByUsername returns the stored avatar for a username, or ErrNotFound when the
// account does not exist or has no avatar.
func (s *Store) AvatarByUsername(ctx context.Context, username string) (Avatar, error) {
	var av Avatar
	err := s.db.QueryRowContext(ctx, `
		SELECT av.mime, av.data, av.updated_at
		FROM account_avatars av JOIN accounts a ON a.id = av.account_id
		WHERE a.username = ? COLLATE NOCASE`, username).Scan(&av.MIME, &av.Data, &av.UpdatedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return Avatar{}, ErrNotFound
	}
	return av, err
}

// queryRower is the part of *sql.DB and *sql.Tx these helpers need.
type queryRower interface {
	QueryRowContext(ctx context.Context, query string, args ...any) *sql.Row
}

func accountExists(ctx context.Context, q queryRower, accountID int64) (bool, error) {
	var one int
	err := q.QueryRowContext(ctx, `SELECT 1 FROM accounts WHERE id = ?`, accountID).Scan(&one)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	return true, nil
}

// factionAndMembership returns the account's chosen faction and whether they are in a clan.
func factionAndMembership(ctx context.Context, q queryRower, accountID int64) (faction string, inClan bool, err error) {
	var in int
	err = q.QueryRowContext(ctx, `
		SELECT COALESCE(p.faction, ''),
		       EXISTS (SELECT 1 FROM clan_members cm WHERE cm.account_id = a.id)
		FROM accounts a
		LEFT JOIN account_profiles p ON p.account_id = a.id
		WHERE a.id = ?`, accountID).Scan(&faction, &in)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return "", false, ErrNotFound
		}
		return "", false, err
	}
	return faction, in != 0, nil
}

func normalizeClanName(name string) (string, error) {
	n := strings.TrimSpace(name)
	count := utf8.RuneCountInString(n)
	if count < MinClanNameLen || count > MaxClanNameLen {
		return "", ErrInvalidClanName
	}
	for _, r := range n {
		if unicode.IsControl(r) {
			return "", ErrInvalidClanName
		}
	}
	return n, nil
}

// normalizeClanTag uppercases the tag and requires 2 to 6 printable characters
// (letters, digits, symbols and spaces are all allowed).
func normalizeClanTag(tag string) (string, error) {
	t := strings.ToUpper(strings.TrimSpace(tag))
	count := utf8.RuneCountInString(t)
	if count < MinClanTagLen || count > MaxClanTagLen {
		return "", ErrInvalidClanTag
	}
	for _, r := range t {
		if unicode.IsControl(r) {
			return "", ErrInvalidClanTag
		}
	}
	return t, nil
}

// ClanForAccount returns the clan an account belongs to with its role and full roster, or
// nil when the account is not in a clan.
func (s *Store) ClanForAccount(ctx context.Context, accountID int64) (*Clan, error) {
	var c Clan
	err := s.db.QueryRowContext(ctx, `
		SELECT c.id, c.name, c.tag, c.faction, cm.role, c.owner_account_id, c.created_at,
		       (SELECT COUNT(*) FROM clan_members x WHERE x.clan_id = c.id)
		FROM clan_members cm JOIN clans c ON c.id = cm.clan_id
		WHERE cm.account_id = ?`, accountID).Scan(
		&c.ID, &c.Name, &c.Tag, &c.Faction, &c.Role, &c.OwnerID, &c.CreatedAt, &c.Members)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if c.Roster, err = s.clanRoster(ctx, c.ID); err != nil {
		return nil, err
	}
	return &c, nil
}

func (s *Store) clanRoster(ctx context.Context, clanID int64) ([]ClanMember, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT cm.account_id, a.username, cm.role, cm.joined_at
		FROM clan_members cm JOIN accounts a ON a.id = cm.account_id
		WHERE cm.clan_id = ?
		ORDER BY CASE cm.role WHEN 'owner' THEN 0 ELSE 1 END, a.username COLLATE NOCASE`, clanID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]ClanMember, 0)
	for rows.Next() {
		var m ClanMember
		if err := rows.Scan(&m.AccountID, &m.Username, &m.Role, &m.JoinedAt); err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

// Clans lists every clan with its member count, ordered case-insensitively by name.
func (s *Store) Clans(ctx context.Context) ([]Clan, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT c.id, c.name, c.tag, c.faction, c.owner_account_id, c.created_at,
		       (SELECT COUNT(*) FROM clan_members x WHERE x.clan_id = c.id)
		FROM clans c
		ORDER BY c.name COLLATE NOCASE`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]Clan, 0)
	for rows.Next() {
		var c Clan
		if err := rows.Scan(&c.ID, &c.Name, &c.Tag, &c.Faction, &c.OwnerID, &c.CreatedAt, &c.Members); err != nil {
			return nil, err
		}
		out = append(out, c)
	}
	return out, rows.Err()
}

// CreateClan makes the account the owner and first member of a new clan tied to its
// faction. The account must have chosen a faction and must not already be in a clan.
func (s *Store) CreateClan(ctx context.Context, accountID int64, name, tag string, now int64) (Clan, error) {
	name, err := normalizeClanName(name)
	if err != nil {
		return Clan{}, err
	}
	tag, err = normalizeClanTag(tag)
	if err != nil {
		return Clan{}, err
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return Clan{}, err
	}
	defer tx.Rollback()
	faction, inClan, err := factionAndMembership(ctx, tx, accountID)
	if err != nil {
		return Clan{}, err
	}
	if inClan {
		return Clan{}, ErrAlreadyInClan
	}
	if faction == FactionNone {
		return Clan{}, ErrClanFactionRequired
	}
	var taken int
	if err := tx.QueryRowContext(ctx, `SELECT COUNT(*) FROM clans WHERE name = ? COLLATE NOCASE`, name).Scan(&taken); err != nil {
		return Clan{}, err
	}
	if taken > 0 {
		return Clan{}, ErrClanNameTaken
	}
	if err := tx.QueryRowContext(ctx, `SELECT COUNT(*) FROM clans WHERE tag = ? COLLATE NOCASE`, tag).Scan(&taken); err != nil {
		return Clan{}, err
	}
	if taken > 0 {
		return Clan{}, ErrClanTagTaken
	}
	res, err := tx.ExecContext(ctx, `
		INSERT INTO clans (name, tag, owner_account_id, faction, created_at)
		VALUES (?, ?, ?, ?, ?)`, name, tag, accountID, faction, now)
	if err != nil {
		if isUniqueErr(err) {
			if strings.Contains(strings.ToLower(err.Error()), "clans.tag") {
				return Clan{}, ErrClanTagTaken
			}
			return Clan{}, ErrClanNameTaken
		}
		if isForeignKeyErr(err) {
			return Clan{}, ErrNotFound
		}
		return Clan{}, err
	}
	clanID, err := res.LastInsertId()
	if err != nil {
		return Clan{}, err
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO clan_members (clan_id, account_id, role, joined_at)
		VALUES (?, ?, 'owner', ?)`, clanID, accountID, now); err != nil {
		if isUniqueErr(err) {
			return Clan{}, ErrAlreadyInClan
		}
		return Clan{}, err
	}
	if err := tx.Commit(); err != nil {
		return Clan{}, err
	}
	return Clan{
		ID: clanID, Name: name, Tag: tag, Faction: faction, Role: ClanRoleOwner,
		OwnerID: accountID, CreatedAt: now, Members: 1,
	}, nil
}

// JoinClan adds an account to the clan matching tag or name (case-insensitively). The
// player must share the clan's faction, be in no other clan, and the clan must have room.
func (s *Store) JoinClan(ctx context.Context, accountID int64, tagOrName string, now int64) (Clan, error) {
	query := strings.TrimSpace(tagOrName)
	if query == "" {
		return Clan{}, ErrClanNotFound
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return Clan{}, err
	}
	defer tx.Rollback()
	var c Clan
	err = tx.QueryRowContext(ctx, `
		SELECT id, name, tag, faction, owner_account_id, created_at,
		       (SELECT COUNT(*) FROM clan_members x WHERE x.clan_id = clans.id)
		FROM clans
		WHERE tag = ? COLLATE NOCASE OR name = ? COLLATE NOCASE
		ORDER BY CASE WHEN tag = ? COLLATE NOCASE THEN 0 ELSE 1 END
		LIMIT 1`, query, query, query).Scan(
		&c.ID, &c.Name, &c.Tag, &c.Faction, &c.OwnerID, &c.CreatedAt, &c.Members)
	if errors.Is(err, sql.ErrNoRows) {
		return Clan{}, ErrClanNotFound
	}
	if err != nil {
		return Clan{}, err
	}
	faction, inClan, err := factionAndMembership(ctx, tx, accountID)
	if err != nil {
		return Clan{}, err
	}
	if inClan {
		return Clan{}, ErrAlreadyInClan
	}
	if faction == FactionNone {
		return Clan{}, ErrClanFactionRequired
	}
	if faction != c.Faction {
		return Clan{}, ErrClanFactionMismatch
	}
	if c.Members >= MaxClanMembers {
		return Clan{}, ErrClanFull
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO clan_members (clan_id, account_id, role, joined_at)
		VALUES (?, ?, 'member', ?)`, c.ID, accountID, now); err != nil {
		if isUniqueErr(err) {
			return Clan{}, ErrAlreadyInClan
		}
		return Clan{}, err
	}
	if err := tx.Commit(); err != nil {
		return Clan{}, err
	}
	c.Role = ClanRoleMember
	c.Members++
	return c, nil
}

// LeaveClan removes a member from their clan. The owner cannot leave: they must disband.
func (s *Store) LeaveClan(ctx context.Context, accountID int64) error {
	var (
		clanID int64
		role   string
	)
	err := s.db.QueryRowContext(ctx, `SELECT clan_id, role FROM clan_members WHERE account_id = ?`, accountID).Scan(&clanID, &role)
	if errors.Is(err, sql.ErrNoRows) {
		return ErrNotInClan
	}
	if err != nil {
		return err
	}
	if role == ClanRoleOwner {
		return ErrOwnerCannotLeave
	}
	_, err = s.db.ExecContext(ctx, `DELETE FROM clan_members WHERE clan_id = ? AND account_id = ?`, clanID, accountID)
	return err
}

// DisbandClan deletes a clan and, through the foreign key, all its memberships. Only the
// owner may disband.
func (s *Store) DisbandClan(ctx context.Context, accountID int64) error {
	var (
		clanID int64
		role   string
	)
	err := s.db.QueryRowContext(ctx, `SELECT clan_id, role FROM clan_members WHERE account_id = ?`, accountID).Scan(&clanID, &role)
	if errors.Is(err, sql.ErrNoRows) {
		return ErrNotInClan
	}
	if err != nil {
		return err
	}
	if role != ClanRoleOwner {
		return ErrNotClanOwner
	}
	_, err = s.db.ExecContext(ctx, `DELETE FROM clans WHERE id = ?`, clanID)
	return err
}

// friendRow is the shared shape of the three friend list queries before conversion.
type friendRow struct {
	accountID int64
	username  string
	faction   string
	avatarAt  int64
	at        int64
}

func (s *Store) queryFriendRows(ctx context.Context, query string, args ...any) ([]friendRow, error) {
	rows, err := s.db.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]friendRow, 0)
	for rows.Next() {
		var r friendRow
		if err := rows.Scan(&r.accountID, &r.username, &r.faction, &r.avatarAt, &r.at); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

func (r friendRow) friend() Friend {
	return Friend{
		AccountID: r.accountID,
		Username:  r.username,
		Faction:   r.faction,
		AvatarURL: avatarURL(r.username, r.avatarAt),
		Since:     r.at,
	}
}

func (r friendRow) request() FriendRequest {
	return FriendRequest{
		AccountID: r.accountID,
		Username:  r.username,
		Faction:   r.faction,
		AvatarURL: avatarURL(r.username, r.avatarAt),
		CreatedAt: r.at,
	}
}

// Friends lists an account's friends, ordered by username, with their faction and avatar.
func (s *Store) Friends(ctx context.Context, accountID int64) ([]Friend, error) {
	rows, err := s.queryFriendRows(ctx, `
		SELECT a.id, a.username, COALESCE(p.faction, ''), COALESCE(av.updated_at, 0), f.created_at
		FROM friends f
		JOIN accounts a ON a.id = f.friend_account_id
		LEFT JOIN account_profiles p ON p.account_id = a.id
		LEFT JOIN account_avatars av ON av.account_id = a.id
		WHERE f.account_id = ?
		ORDER BY a.username COLLATE NOCASE`, accountID)
	if err != nil {
		return nil, err
	}
	out := make([]Friend, 0, len(rows))
	for _, r := range rows {
		out = append(out, r.friend())
	}
	return out, nil
}

// IncomingFriendRequests lists the requests other accounts have sent to accountID.
func (s *Store) IncomingFriendRequests(ctx context.Context, accountID int64) ([]FriendRequest, error) {
	rows, err := s.queryFriendRows(ctx, `
		SELECT a.id, a.username, COALESCE(p.faction, ''), COALESCE(av.updated_at, 0), r.created_at
		FROM friend_requests r
		JOIN accounts a ON a.id = r.from_account_id
		LEFT JOIN account_profiles p ON p.account_id = a.id
		LEFT JOIN account_avatars av ON av.account_id = a.id
		WHERE r.to_account_id = ?
		ORDER BY a.username COLLATE NOCASE`, accountID)
	if err != nil {
		return nil, err
	}
	out := make([]FriendRequest, 0, len(rows))
	for _, r := range rows {
		out = append(out, r.request())
	}
	return out, nil
}

// OutgoingFriendRequests lists the requests accountID has sent to other accounts.
func (s *Store) OutgoingFriendRequests(ctx context.Context, accountID int64) ([]FriendRequest, error) {
	rows, err := s.queryFriendRows(ctx, `
		SELECT a.id, a.username, COALESCE(p.faction, ''), COALESCE(av.updated_at, 0), r.created_at
		FROM friend_requests r
		JOIN accounts a ON a.id = r.to_account_id
		LEFT JOIN account_profiles p ON p.account_id = a.id
		LEFT JOIN account_avatars av ON av.account_id = a.id
		WHERE r.from_account_id = ?
		ORDER BY a.username COLLATE NOCASE`, accountID)
	if err != nil {
		return nil, err
	}
	out := make([]FriendRequest, 0, len(rows))
	for _, r := range rows {
		out = append(out, r.request())
	}
	return out, nil
}

// SendFriendRequest sends a friend request from one account to another. Sending is
// idempotent: a duplicate pending request is reported as already sent, an existing
// friendship as already friends, and if the target already has a pending request to the
// sender the two are made friends immediately (FriendRequestAutoAccepted).
func (s *Store) SendFriendRequest(ctx context.Context, fromAccountID, toAccountID, now int64) (FriendRequestOutcome, error) {
	if fromAccountID == toAccountID {
		return FriendRequestSent, ErrCannotFriendSelf
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return FriendRequestSent, err
	}
	defer tx.Rollback()
	exists, err := accountExists(ctx, tx, toAccountID)
	if err != nil {
		return FriendRequestSent, err
	}
	if !exists {
		return FriendRequestSent, ErrPlayerNotFound
	}
	// Friendships are symmetric; treat either row as already friends and tidy up any
	// stale requests between the two.
	var friends int
	if err := tx.QueryRowContext(ctx, `
		SELECT COUNT(*) FROM friends
		WHERE (account_id = ? AND friend_account_id = ?)
		   OR (account_id = ? AND friend_account_id = ?)`,
		fromAccountID, toAccountID, toAccountID, fromAccountID).Scan(&friends); err != nil {
		return FriendRequestSent, err
	}
	if friends > 0 {
		if _, err := tx.ExecContext(ctx, `
			DELETE FROM friend_requests
			WHERE (from_account_id = ? AND to_account_id = ?)
			   OR (from_account_id = ? AND to_account_id = ?)`,
			fromAccountID, toAccountID, toAccountID, fromAccountID); err != nil {
			return FriendRequestSent, err
		}
		if err := tx.Commit(); err != nil {
			return FriendRequestSent, err
		}
		return FriendRequestAlreadyFriends, nil
	}
	// If the target already asked us, accept their request instead of making a second one.
	var reverse int
	if err := tx.QueryRowContext(ctx, `
		SELECT COUNT(*) FROM friend_requests WHERE from_account_id = ? AND to_account_id = ?`,
		toAccountID, fromAccountID).Scan(&reverse); err != nil {
		return FriendRequestSent, err
	}
	if reverse > 0 {
		if _, err := tx.ExecContext(ctx, `
			INSERT OR IGNORE INTO friends (account_id, friend_account_id, created_at)
			VALUES (?, ?, ?), (?, ?, ?)`,
			fromAccountID, toAccountID, now, toAccountID, fromAccountID, now); err != nil {
			return FriendRequestSent, err
		}
		if _, err := tx.ExecContext(ctx, `
			DELETE FROM friend_requests
			WHERE (from_account_id = ? AND to_account_id = ?)
			   OR (from_account_id = ? AND to_account_id = ?)`,
			fromAccountID, toAccountID, toAccountID, fromAccountID); err != nil {
			return FriendRequestSent, err
		}
		if err := tx.Commit(); err != nil {
			return FriendRequestSent, err
		}
		return FriendRequestAutoAccepted, nil
	}
	var same int
	if err := tx.QueryRowContext(ctx, `
		SELECT COUNT(*) FROM friend_requests WHERE from_account_id = ? AND to_account_id = ?`,
		fromAccountID, toAccountID).Scan(&same); err != nil {
		return FriendRequestSent, err
	}
	if same > 0 {
		return FriendRequestAlreadySent, nil
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO friend_requests (from_account_id, to_account_id, created_at)
		VALUES (?, ?, ?)`, fromAccountID, toAccountID, now); err != nil {
		if isUniqueErr(err) {
			return FriendRequestAlreadySent, nil
		}
		if isForeignKeyErr(err) {
			return FriendRequestSent, ErrPlayerNotFound
		}
		return FriendRequestSent, err
	}
	if err := tx.Commit(); err != nil {
		return FriendRequestSent, err
	}
	return FriendRequestSent, nil
}

// AcceptFriendRequest accepts the pending request from fromAccountID to accountID, writing
// both friendship rows and removing the request. Accepting again once the two are friends
// is a no-op.
func (s *Store) AcceptFriendRequest(ctx context.Context, accountID, fromAccountID, now int64) error {
	if accountID == fromAccountID {
		return ErrRequestNotFound
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var pending int
	if err := tx.QueryRowContext(ctx, `
		SELECT COUNT(*) FROM friend_requests WHERE from_account_id = ? AND to_account_id = ?`,
		fromAccountID, accountID).Scan(&pending); err != nil {
		return err
	}
	if pending == 0 {
		var rows int
		if err := tx.QueryRowContext(ctx, `
			SELECT COUNT(*) FROM friends
			WHERE (account_id = ? AND friend_account_id = ?)
			   OR (account_id = ? AND friend_account_id = ?)`,
			accountID, fromAccountID, fromAccountID, accountID).Scan(&rows); err != nil {
			return err
		}
		if rows == 2 {
			return nil
		}
		return ErrRequestNotFound
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT OR IGNORE INTO friends (account_id, friend_account_id, created_at)
		VALUES (?, ?, ?), (?, ?, ?)`,
		accountID, fromAccountID, now, fromAccountID, accountID, now); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, `
		DELETE FROM friend_requests
		WHERE (from_account_id = ? AND to_account_id = ?)
		   OR (from_account_id = ? AND to_account_id = ?)`,
		fromAccountID, accountID, accountID, fromAccountID); err != nil {
		return err
	}
	return tx.Commit()
}

// DeclineFriendRequest removes the pending request from fromAccountID to accountID.
func (s *Store) DeclineFriendRequest(ctx context.Context, accountID, fromAccountID int64) error {
	res, err := s.db.ExecContext(ctx, `
		DELETE FROM friend_requests WHERE from_account_id = ? AND to_account_id = ?`,
		fromAccountID, accountID)
	if err != nil {
		return err
	}
	n, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if n == 0 {
		return ErrRequestNotFound
	}
	return nil
}

// CancelFriendRequest removes a pending request the account sent to toAccountID.
func (s *Store) CancelFriendRequest(ctx context.Context, accountID, toAccountID int64) error {
	res, err := s.db.ExecContext(ctx, `
		DELETE FROM friend_requests WHERE from_account_id = ? AND to_account_id = ?`,
		accountID, toAccountID)
	if err != nil {
		return err
	}
	n, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if n == 0 {
		return ErrRequestNotFound
	}
	return nil
}

// RemoveFriend deletes the friendship in both directions. Removing a non-friend is a no-op.
func (s *Store) RemoveFriend(ctx context.Context, accountID, friendAccountID int64) error {
	if accountID == friendAccountID {
		return nil
	}
	_, err := s.db.ExecContext(ctx, `
		DELETE FROM friends
		WHERE (account_id = ? AND friend_account_id = ?)
		   OR (account_id = ? AND friend_account_id = ?)`,
		accountID, friendAccountID, friendAccountID, accountID)
	return err
}
