package web

import (
	"context"
	"net/http"
	"sort"
	"strings"

	"soldatreloaded/platform/internal/store"
)

func (s *Server) viewerAccountID(r *http.Request) int64 {
	if strings.HasPrefix(r.Header.Get("Authorization"), "Bearer ") {
		if account, err := s.bearerAccount(r); err == nil {
			return account.ID
		}
	}
	if account := s.webAccount(r); account != nil {
		return account.ID
	}
	return 0
}

func (s *Server) profileVisible(ctx context.Context, viewerID, targetID int64) (bool, error) {
	return s.store.CanViewProfile(ctx, viewerID, targetID)
}

func privateAccount(account store.Account, keepHonour bool) store.Account {
	account.MMRGames = 0
	account.CreatedAt = 0
	account.LastSeenAt = 0
	account.Honour = 0
	account.Dishonour = 0
	if !keepHonour {
		account.HonourScore = 0
	}
	return account
}

func (s *Server) leaderEntries(ctx context.Context, viewerID int64, rated []store.RatedAccount, sortKey string) ([]leaderEntry, error) {
	entries := make([]leaderEntry, 0, len(rated))
	for _, e := range rated {
		visible, err := s.profileVisible(ctx, viewerID, e.Account.ID)
		if err != nil {
			return nil, err
		}
		entry := leaderEntry{Account: e.Account, Stats: e.Stats, Private: !visible}
		if !visible {
			entry.Account = privateAccount(entry.Account, true)
			entry.Stats = store.Stats{}
		}
		entries = append(entries, entry)
	}
	if sortKey == store.GatherSortScore {
		sort.SliceStable(entries, func(i, j int) bool {
			if entries[i].Private != entries[j].Private {
				return !entries[i].Private
			}
			if entries[i].Private {
				if entries[i].Account.MMR != entries[j].Account.MMR {
					return entries[i].Account.MMR > entries[j].Account.MMR
				}
				return strings.ToLower(entries[i].Account.Username) < strings.ToLower(entries[j].Account.Username)
			}
			return false
		})
	}
	return entries, nil
}

func (s *Server) protectMemberStats(ctx context.Context, viewerID int64, members []store.MemberStats) error {
	for i := range members {
		visible, err := s.profileVisible(ctx, viewerID, members[i].AccountID)
		if err != nil {
			return err
		}
		if !visible {
			members[i].Private = true
			members[i].Gathers, members[i].Wins, members[i].Losses = 0, 0, 0
			members[i].Kills, members[i].Deaths, members[i].KDRatio, members[i].Captures = 0, 0, 0, 0
		}
	}
	return nil
}

func (s *Server) protectFriendRows(ctx context.Context, viewerID int64, friends []store.Friend) error {
	for i := range friends {
		visible, err := s.profileVisible(ctx, viewerID, friends[i].AccountID)
		if err != nil {
			return err
		}
		if !visible {
			friends[i].Faction = ""
			friends[i].AvatarURL = ""
		}
	}
	return nil
}

func (s *Server) protectFriendRequests(ctx context.Context, viewerID int64, requests []store.FriendRequest) error {
	for i := range requests {
		visible, err := s.profileVisible(ctx, viewerID, requests[i].AccountID)
		if err != nil {
			return err
		}
		if !visible {
			requests[i].Faction = ""
			requests[i].AvatarURL = ""
		}
	}
	return nil
}

func (s *Server) protectDeathmatchEntries(ctx context.Context, viewerID int64, entries []store.DeathmatchEntry) error {
	for i := range entries {
		visible, err := s.profileVisible(ctx, viewerID, entries[i].Account.ID)
		if err != nil {
			return err
		}
		if !visible {
			entries[i].Private = true
			entries[i].Account = privateAccount(entries[i].Account, true)
			entries[i].Kills, entries[i].Deaths, entries[i].Rounds = 0, 0, 0
			entries[i].KDRatio, entries[i].Wins, entries[i].WinRate = 0, 0, 0
		}
	}
	return nil
}

func (s *Server) protectSSMEntries(ctx context.Context, viewerID int64, entries []store.SSMEntry) error {
	for i := range entries {
		visible, err := s.profileVisible(ctx, viewerID, entries[i].Account.ID)
		if err != nil {
			return err
		}
		if !visible {
			entries[i].Private = true
			entries[i].Account = privateAccount(entries[i].Account, true)
			entries[i].Kills, entries[i].Deaths, entries[i].Rounds = 0, 0, 0
			entries[i].KDRatio, entries[i].Wins, entries[i].WinRate = 0, 0, 0
		}
	}
	return nil
}

func (s *Server) protectRunTimes(ctx context.Context, viewerID int64, entries []store.RunMapTime) error {
	for i := range entries {
		visible, err := s.profileVisible(ctx, viewerID, entries[i].Account.ID)
		if err != nil {
			return err
		}
		if !visible {
			entries[i].Private = true
			entries[i].Account = privateAccount(entries[i].Account, true)
			entries[i].Ticks, entries[i].AchievedAt = 0, 0
		}
	}
	return nil
}

func (s *Server) protectRunRanks(ctx context.Context, viewerID int64, entries []store.RunRankingEntry) error {
	for i := range entries {
		visible, err := s.profileVisible(ctx, viewerID, entries[i].Account.ID)
		if err != nil {
			return err
		}
		if !visible {
			entries[i].Private = true
			entries[i].Account = privateAccount(entries[i].Account, true)
			entries[i].Points, entries[i].Gold, entries[i].Silver, entries[i].Bronze = 0, 0, 0, 0
		}
	}
	return nil
}
