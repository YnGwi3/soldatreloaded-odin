package store

import (
	"context"
	"database/sql"
	"errors"
	"strings"
	"unicode"
	"unicode/utf8"
)

// Social chat channels. The values are stored in social_messages.channel and are a
// contract with the gather server, which polls the table directly.
const (
	ChatChannelFaction = "faction"
	ChatChannelClan    = "clan"
	ChatChannelDM      = "dm"
)

// Chat text limits and paging defaults.
const (
	MaxChatTextLength = 200
	DefaultChatLimit  = 50
	MaxChatLimit      = 100
)

// SocialMessage is one row of the unified social chat with usernames resolved for the
// API. TargetID/Target are zero/empty for faction and clan messages; ClanID is zero for
// non-clan messages; Faction is empty except on faction messages.
type SocialMessage struct {
	ID        int64  `json:"id"`
	Channel   string `json:"channel"`
	Faction   string `json:"faction"`
	ClanID    int64  `json:"clan_id"`
	SenderID  int64  `json:"sender_id"`
	Sender    string `json:"sender"`
	TargetID  int64  `json:"target_id"`
	Target    string `json:"target"`
	Text      string `json:"text"`
	CreatedAt int64  `json:"created_at"`
}

// normalizeChatText trims the text and enforces a non-empty, valid UTF-8, single-line
// message of at most MaxChatTextLength code points. Control characters (including
// newlines and tabs) are rejected.
func normalizeChatText(text string) (string, error) {
	t := strings.TrimSpace(text)
	if t == "" || !utf8.ValidString(t) || utf8.RuneCountInString(t) > MaxChatTextLength {
		return "", ErrInvalidChatText
	}
	for _, r := range t {
		if unicode.IsControl(r) {
			return "", ErrInvalidChatText
		}
	}
	return t, nil
}

// SocialChatMessages returns the messages visible to an account, in ascending id order.
// Visibility is: faction messages of the account's current faction, clan messages of the
// account's current clan, and direct messages where the account is the sender or target.
// With after == 0 it returns the most recent `limit` visible messages; with after > 0 it
// returns the visible messages with id > after (up to `limit`). limit defaults to 50 and
// is clamped to 100.
func (s *Store) SocialChatMessages(ctx context.Context, accountID, after int64, limit int) ([]SocialMessage, error) {
	if limit <= 0 {
		limit = DefaultChatLimit
	}
	if limit > MaxChatLimit {
		limit = MaxChatLimit
	}
	if after < 0 {
		after = 0
	}
	var (
		faction string
		clanID  int64
	)
	if err := s.db.QueryRowContext(ctx, `
		SELECT COALESCE(p.faction, ''),
		       COALESCE((SELECT cm.clan_id FROM clan_members cm WHERE cm.account_id = a.id), 0)
		FROM accounts a
		LEFT JOIN account_profiles p ON p.account_id = a.id
		WHERE a.id = ?`, accountID).Scan(&faction, &clanID); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return nil, ErrNotFound
		}
		return nil, err
	}
	visible := `((m.channel = 'faction' AND m.faction = ? AND m.faction <> '')
		OR (m.channel = 'clan' AND m.clan_id = ? AND ? > 0)
		OR (m.channel = 'dm' AND (m.sender_account_id = ? OR m.target_account_id = ?)))`
	args := []any{faction, clanID, clanID, accountID, accountID}
	order, extra := "DESC", ""
	if after > 0 {
		order, extra = "ASC", " AND m.id > ?"
	}
	query := `
		SELECT m.id, m.channel, m.faction, COALESCE(m.clan_id, 0),
		       m.sender_account_id, s.username,
		       COALESCE(m.target_account_id, 0), COALESCE(t.username, ''),
		       m.text, m.created_at
		FROM social_messages m
		JOIN accounts s ON s.id = m.sender_account_id
		LEFT JOIN accounts t ON t.id = m.target_account_id
		WHERE ` + visible + extra + `
		ORDER BY m.id ` + order + `
		LIMIT ?`
	if after > 0 {
		args = append(args, after, limit)
	} else {
		args = append(args, limit)
	}
	rows, err := s.db.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]SocialMessage, 0)
	for rows.Next() {
		var m SocialMessage
		if err := rows.Scan(&m.ID, &m.Channel, &m.Faction, &m.ClanID,
			&m.SenderID, &m.Sender, &m.TargetID, &m.Target, &m.Text, &m.CreatedAt); err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	if after == 0 {
		// The query took the newest rows first; the API returns them oldest first.
		for i, j := 0, len(out)-1; i < j; i, j = i+1, j-1 {
			out[i], out[j] = out[j], out[i]
		}
	}
	return out, nil
}

// SendSocialChat validates and stores one chat message and returns it with usernames
// resolved. Faction chat requires a chosen faction, clan chat requires a current clan,
// and a direct message requires `to` to exist and be a friend (not the sender).
func (s *Store) SendSocialChat(ctx context.Context, accountID int64, channel, text, to string, now int64) (SocialMessage, error) {
	channel = strings.ToLower(strings.TrimSpace(channel))
	text, err := normalizeChatText(text)
	if err != nil {
		return SocialMessage{}, err
	}
	switch channel {
	case ChatChannelFaction, ChatChannelClan, ChatChannelDM:
	default:
		return SocialMessage{}, ErrInvalidChatChannel
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return SocialMessage{}, err
	}
	defer tx.Rollback()
	var (
		senderName string
		faction    string
		clanID     int64
	)
	err = tx.QueryRowContext(ctx, `
		SELECT a.username, COALESCE(p.faction, ''),
		       COALESCE((SELECT cm.clan_id FROM clan_members cm WHERE cm.account_id = a.id), 0)
		FROM accounts a
		LEFT JOIN account_profiles p ON p.account_id = a.id
		WHERE a.id = ?`, accountID).Scan(&senderName, &faction, &clanID)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return SocialMessage{}, ErrNotFound
		}
		return SocialMessage{}, err
	}
	message := SocialMessage{
		Channel:   channel,
		SenderID:  accountID,
		Sender:    senderName,
		Text:      text,
		CreatedAt: now,
	}
	var clanArg, targetArg any
	switch channel {
	case ChatChannelFaction:
		if faction == FactionNone {
			return SocialMessage{}, ErrChatFactionRequired
		}
		message.Faction = faction
	case ChatChannelClan:
		if clanID == 0 {
			return SocialMessage{}, ErrChatClanRequired
		}
		clanArg = clanID
		message.ClanID = clanID
	case ChatChannelDM:
		to = strings.TrimSpace(to)
		if to == "" {
			return SocialMessage{}, ErrChatDMNoTarget
		}
		var (
			targetID   int64
			targetName string
		)
		err := tx.QueryRowContext(ctx, `SELECT id, username FROM accounts WHERE username = ? COLLATE NOCASE`, to).Scan(&targetID, &targetName)
		if err != nil {
			if errors.Is(err, sql.ErrNoRows) {
				return SocialMessage{}, ErrPlayerNotFound
			}
			return SocialMessage{}, err
		}
		if targetID == accountID {
			return SocialMessage{}, ErrChatDMSelf
		}
		var friendship int
		if err := tx.QueryRowContext(ctx, `
			SELECT COUNT(*) FROM friends
			WHERE (account_id = ? AND friend_account_id = ?)
			   OR (account_id = ? AND friend_account_id = ?)`,
			accountID, targetID, targetID, accountID).Scan(&friendship); err != nil {
			return SocialMessage{}, err
		}
		if friendship == 0 {
			return SocialMessage{}, ErrChatDMNotFriends
		}
		targetArg = targetID
		message.TargetID = targetID
		message.Target = targetName
	}
	res, err := tx.ExecContext(ctx, `
		INSERT INTO social_messages (channel, faction, clan_id, sender_account_id, target_account_id, text, created_at)
		VALUES (?, ?, ?, ?, ?, ?, ?)`,
		channel, message.Faction, clanArg, accountID, targetArg, text, now)
	if err != nil {
		if isForeignKeyErr(err) {
			return SocialMessage{}, ErrNotFound
		}
		return SocialMessage{}, err
	}
	id, err := res.LastInsertId()
	if err != nil {
		return SocialMessage{}, err
	}
	if err := tx.Commit(); err != nil {
		return SocialMessage{}, err
	}
	message.ID = id
	return message, nil
}
