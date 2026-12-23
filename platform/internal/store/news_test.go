package store

import (
	"context"
	"errors"
	"fmt"
	"testing"
)

func TestNewsCreateListOrderAndMine(t *testing.T) {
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

	// Alice's older story, Bob's story, then Alice's newest story in the same second as
	// Bob's so the id tie-break has to put Alice's newer row first.
	a1, err := st.CreateNews(ctx, alice.ID, alice.Username, "Community", "Alice old", "first body", now-20)
	if err != nil {
		t.Fatal(err)
	}
	if a1.ID <= 0 || a1.AccountID != alice.ID || a1.Author != "Alice" || a1.Tag != "Community" ||
		a1.Title != "Alice old" || a1.Body != "first body" || a1.CreatedAt != now-20 || !a1.Mine {
		t.Fatalf("created news = %+v", a1)
	}
	b1, err := st.CreateNews(ctx, bob.ID, bob.Username, "Announcement", "Bob middle", "second body", now-10)
	if err != nil {
		t.Fatal(err)
	}
	a2, err := st.CreateNews(ctx, alice.ID, alice.Username, "Community", "Alice newest", "third body\n\nsecond paragraph", now-10)
	if err != nil {
		t.Fatal(err)
	}
	if a2.ID <= b1.ID {
		t.Fatalf("ids should increase: b1=%d a2=%d", b1.ID, a2.ID)
	}
	if count, err := st.NewsCount(ctx); err != nil || count != 3 {
		t.Fatalf("NewsCount = %d, %v; want 3", count, err)
	}

	titles := func(items []NewsItem) []string {
		out := make([]string, len(items))
		for i, n := range items {
			out[i] = n.Title
		}
		return out
	}
	checkTitles := func(label string, items []NewsItem, want ...string) {
		t.Helper()
		got := titles(items)
		if fmt.Sprint(got) != fmt.Sprint(want) {
			t.Errorf("%s order = %v, want %v", label, got, want)
		}
	}

	// Newest first (created_at desc), then id desc for equal timestamps.
	guest, err := st.ListNews(ctx, 10, 0)
	if err != nil {
		t.Fatal(err)
	}
	checkTitles("guest", guest, "Alice newest", "Bob middle", "Alice old")
	for _, n := range guest {
		if n.Mine {
			t.Errorf("guest list marks %q as mine", n.Title)
		}
	}
	if guest[0].Body != "third body\n\nsecond paragraph" {
		t.Errorf("body round-trip = %q", guest[0].Body)
	}

	// Mine is per viewer.
	aliceView, err := st.ListNews(ctx, 10, alice.ID)
	if err != nil {
		t.Fatal(err)
	}
	checkTitles("alice", aliceView, "Alice newest", "Bob middle", "Alice old")
	for _, n := range aliceView {
		wantMine := n.Author == "Alice"
		if n.Mine != wantMine {
			t.Errorf("alice view %q mine = %v, want %v", n.Title, n.Mine, wantMine)
		}
	}
	bobView, err := st.ListNews(ctx, 10, bob.ID)
	if err != nil {
		t.Fatal(err)
	}
	for _, n := range bobView {
		wantMine := n.Author == "Bob"
		if n.Mine != wantMine {
			t.Errorf("bob view %q mine = %v, want %v", n.Title, n.Mine, wantMine)
		}
	}

	limited, err := st.ListNews(ctx, 2, 0)
	if err != nil {
		t.Fatal(err)
	}
	checkTitles("limit 2", limited, "Alice newest", "Bob middle")
}

func TestNewsListDefaultAndMaxLimit(t *testing.T) {
	if got := NormalizeNewsLimit(0); got != DefaultNewsLimit {
		t.Errorf("NormalizeNewsLimit(0) = %d, want %d", got, DefaultNewsLimit)
	}
	if got := NormalizeNewsLimit(-3); got != DefaultNewsLimit {
		t.Errorf("NormalizeNewsLimit(-3) = %d, want %d", got, DefaultNewsLimit)
	}
	if got := NormalizeNewsLimit(7); got != 7 {
		t.Errorf("NormalizeNewsLimit(7) = %d, want 7", got)
	}
	if got := NormalizeNewsLimit(1000); got != MaxNewsLimit {
		t.Errorf("NormalizeNewsLimit(1000) = %d, want %d", got, MaxNewsLimit)
	}

	st := openTest(t)
	ctx := context.Background()
	now := int64(1_800_000_000)
	alice, err := st.CreateAccount(ctx, "Alice", "hash", now)
	if err != nil {
		t.Fatal(err)
	}
	const total = 55
	for i := 0; i < total; i++ {
		if _, err := st.CreateNews(ctx, alice.ID, alice.Username, "Community", fmt.Sprintf("Story %02d", i), "body", now); err != nil {
			t.Fatal(err)
		}
	}
	// Non-positive limit means the default 50 rows; equal timestamps order by id desc, so
	// the newest 50 are Story 54 down to Story 05.
	board, err := st.ListNews(ctx, 0, 0)
	if err != nil {
		t.Fatal(err)
	}
	if len(board) != DefaultNewsLimit {
		t.Fatalf("default list = %d rows, want %d", len(board), DefaultNewsLimit)
	}
	if board[0].Title != "Story 54" || board[len(board)-1].Title != "Story 05" {
		t.Errorf("default list spans %q..%q, want Story 54..Story 05", board[0].Title, board[len(board)-1].Title)
	}
	all, err := st.ListNews(ctx, 1000, 0)
	if err != nil {
		t.Fatal(err)
	}
	if len(all) != total {
		t.Fatalf("large limit list = %d rows, want %d", len(all), total)
	}
	if all[0].Title != "Story 54" || all[len(all)-1].Title != "Story 00" {
		t.Errorf("full list spans %q..%q, want Story 54..Story 00", all[0].Title, all[len(all)-1].Title)
	}
}

func TestNewsDeleteOwnership(t *testing.T) {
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
	item, err := st.CreateNews(ctx, alice.ID, alice.Username, "Community", "Alice's story", "body", now)
	if err != nil {
		t.Fatal(err)
	}

	// A non-owner cannot delete it, and the row stays.
	if err := st.DeleteNews(ctx, item.ID, bob.ID); !errors.Is(err, ErrNotNewsOwner) {
		t.Errorf("non-owner delete = %v, want ErrNotNewsOwner", err)
	}
	if count, err := st.NewsCount(ctx); err != nil || count != 1 {
		t.Fatalf("news after non-owner delete = %d, %v; want 1", count, err)
	}

	// Official ids have no row, so they are not found and cannot be deleted.
	if err := st.DeleteNews(ctx, 1000001, alice.ID); !errors.Is(err, ErrNotFound) {
		t.Errorf("official id delete = %v, want ErrNotFound", err)
	}
	if err := st.DeleteNews(ctx, 987654, alice.ID); !errors.Is(err, ErrNotFound) {
		t.Errorf("missing id delete = %v, want ErrNotFound", err)
	}

	if err := st.DeleteNews(ctx, item.ID, alice.ID); err != nil {
		t.Fatalf("owner delete: %v", err)
	}
	if count, err := st.NewsCount(ctx); err != nil || count != 0 {
		t.Fatalf("news after owner delete = %d, %v; want 0", count, err)
	}
	if err := st.DeleteNews(ctx, item.ID, alice.ID); !errors.Is(err, ErrNotFound) {
		t.Errorf("second delete = %v, want ErrNotFound", err)
	}

	// Deleting an account removes that author's news through the foreign key.
	if _, err := st.CreateNews(ctx, bob.ID, bob.Username, "Community", "Bob's story", "body", now+5); err != nil {
		t.Fatal(err)
	}
	if _, err := st.DB().ExecContext(ctx, `DELETE FROM accounts WHERE id = ?`, bob.ID); err != nil {
		t.Fatal(err)
	}
	if count, err := st.NewsCount(ctx); err != nil || count != 0 {
		t.Fatalf("news after account delete = %d, %v; want 0", count, err)
	}
}
