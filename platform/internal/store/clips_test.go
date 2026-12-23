package store

import (
	"context"
	"errors"
	"fmt"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestClipCreateListDownloadAndViewerState(t *testing.T) {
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

	demo1 := []byte("SRDM demo bytes one")
	voice1 := append([]byte("RIFF"), []byte("0000WAVEfmt voice bytes")...)
	clip1, err := st.CreateClip(ctx, alice.ID, alice.Username, "First clip", "ctf_Mint", 12, demo1, voice1, nil, nil, nil, now+10)
	if err != nil {
		t.Fatalf("create clip 1: %v", err)
	}
	if clip1.ID <= 0 || clip1.Title != "First clip" || clip1.Author != "Alice" || clip1.AccountID != alice.ID ||
		clip1.Map != "ctf_Mint" || clip1.DurationSeconds != 12 || clip1.CreatedAt != now+10 ||
		clip1.Week != ISOWeek(now+10) || clip1.DemoSize != len(demo1) || clip1.VoiceSize != len(voice1) ||
		!clip1.HasVoice || !clip1.Mine || clip1.Reported {
		t.Fatalf("unexpected created clip: %+v", clip1)
	}

	clip2, err := st.CreateClip(ctx, bob.ID, bob.Username, "Second clip", "", 5, []byte("second demo"), nil, nil, nil, nil, now+20)
	if err != nil {
		t.Fatalf("create clip 2: %v", err)
	}
	if clip2.HasVoice || clip2.VoiceSize != 0 || !clip2.Mine || clip2.Map != "" {
		t.Fatalf("unexpected voice-less clip: %+v", clip2)
	}
	clip3, err := st.CreateClip(ctx, carol.ID, carol.Username, "Carol's clip", "ctf_Guardian", 30, []byte("carol demo"), nil, nil, nil, nil, now+30)
	if err != nil {
		t.Fatalf("create clip 3: %v", err)
	}

	// Guests see every clip newest first, with Mine false.
	guestClips, err := st.Clips(ctx, 50, 0, ClipReporterIP("203.0.113.9"))
	if err != nil {
		t.Fatal(err)
	}
	if len(guestClips) != 3 {
		t.Fatalf("guest list: got %d clips, want 3", len(guestClips))
	}
	if guestClips[0].ID != clip3.ID || guestClips[1].ID != clip2.ID || guestClips[2].ID != clip1.ID {
		t.Fatalf("clips are not newest first: %d, %d, %d", guestClips[0].ID, guestClips[1].ID, guestClips[2].ID)
	}
	for _, c := range guestClips {
		if c.Mine || c.Reported {
			t.Fatalf("guest clip state: %+v", c)
		}
	}

	// Alice sees her own clip as Mine and the others as not.
	aliceClips, err := st.Clips(ctx, 50, alice.ID, ClipReporterAccount(alice.ID))
	if err != nil {
		t.Fatal(err)
	}
	for _, c := range aliceClips {
		wantMine := c.AccountID == alice.ID
		if c.Mine != wantMine {
			t.Fatalf("clip %d: mine = %v, want %v", c.ID, c.Mine, wantMine)
		}
	}

	// Limit is applied and normalized.
	limited, err := st.Clips(ctx, 2, 0, "")
	if err != nil || len(limited) != 2 {
		t.Fatalf("limit 2: %d clips, %v", len(limited), err)
	}
	if many, err := st.Clips(ctx, 0, 0, ""); err != nil || len(many) != 3 {
		t.Fatalf("default limit: %d clips, %v", len(many), err)
	}

	// Metadata lookup does not mark ownership unless a viewer is supplied.
	byID, err := st.ClipByID(ctx, clip1.ID)
	if err != nil || byID.ID != clip1.ID || byID.Mine || byID.Reported || byID.DemoSize != len(demo1) {
		t.Fatalf("ClipByID: %+v, %v", byID, err)
	}
	withViewer, err := st.ClipWithViewer(ctx, clip2.ID, bob.ID, ClipReporterAccount(bob.ID))
	if err != nil || !withViewer.Mine || withViewer.Reported {
		t.Fatalf("ClipWithViewer for bob: %+v, %v", withViewer, err)
	}
	if _, err := st.ClipByID(ctx, 99999); !errors.Is(err, ErrNotFound) {
		t.Fatalf("missing clip lookup: %v", err)
	}
	if _, err := st.ClipWithViewer(ctx, 99999, alice.ID, ""); !errors.Is(err, ErrNotFound) {
		t.Fatalf("missing clip viewer lookup: %v", err)
	}

	// Raw bytes download and missing voice handling.
	demo, err := st.ClipDemo(ctx, clip1.ID)
	if err != nil || string(demo) != string(demo1) {
		t.Fatalf("ClipDemo: %q, %v", demo, err)
	}
	voice, err := st.ClipVoice(ctx, clip1.ID)
	if err != nil || string(voice) != string(voice1) {
		t.Fatalf("ClipVoice: %q, %v", voice, err)
	}
	if _, err := st.ClipVoice(ctx, clip2.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("voice-less ClipVoice: %v", err)
	}
	if _, err := st.ClipDemo(ctx, 99999); !errors.Is(err, ErrNotFound) {
		t.Fatalf("missing ClipDemo: %v", err)
	}
	if _, err := st.ClipVoice(ctx, 99999); !errors.Is(err, ErrNotFound) {
		t.Fatalf("missing ClipVoice: %v", err)
	}

	// Counts per account: one clip each, since every clip comes from a different account.
	if n, err := st.CountClipsByAccount(ctx, alice.ID); err != nil || n != 1 {
		t.Fatalf("alice count: %d, %v", n, err)
	}
	if n, err := st.CountClipsByAccount(ctx, bob.ID); err != nil || n != 1 {
		t.Fatalf("bob count: %d, %v", n, err)
	}
	if n, err := st.CountClipsByAccount(ctx, carol.ID); err != nil || n != 1 {
		t.Fatalf("carol count: %d, %v", n, err)
	}
	if n, err := st.CountClipsByAccount(ctx, 99999); err != nil || n != 0 {
		t.Fatalf("unknown account count: %d, %v", n, err)
	}

	// A clip needs demo bytes.
	if _, err := st.CreateClip(ctx, alice.ID, alice.Username, "No demo", "", 5, nil, nil, nil, nil, nil, now+40); !errors.Is(err, ErrClipDemoEmpty) {
		t.Fatalf("empty demo: %v", err)
	}
}

func TestClipLimitPerAccount(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	now := int64(1_800_000_000)
	if MaxClipsPerAccount != 1 {
		t.Fatalf("MaxClipsPerAccount = %d, want 1", MaxClipsPerAccount)
	}
	if msg := ErrClipLimit.Error(); !strings.Contains(msg, "at most 1 clip") || strings.Contains(msg, "clips") {
		t.Fatalf("ErrClipLimit text = %q, want singular \"at most 1 clip\"", msg)
	}
	alice, err := st.CreateAccount(ctx, "Alice", "hash", now)
	if err != nil {
		t.Fatal(err)
	}
	bob, err := st.CreateAccount(ctx, "Bob", "hash", now)
	if err != nil {
		t.Fatal(err)
	}

	var ids []int64
	for i := 0; i < MaxClipsPerAccount; i++ {
		c, err := st.CreateClip(ctx, alice.ID, alice.Username, fmt.Sprintf("Clip %d", i+1), "ctf_Mint", 10, []byte("demo"), nil, nil, nil, nil, now+int64(i))
		if err != nil {
			t.Fatalf("create clip %d: %v", i+1, err)
		}
		ids = append(ids, c.ID)
	}
	if _, err := st.CreateClip(ctx, alice.ID, alice.Username, "One too many", "ctf_Mint", 10, []byte("demo"), nil, nil, nil, nil, now+10); !errors.Is(err, ErrClipLimit) {
		t.Fatalf("second clip: got %v, want ErrClipLimit", err)
	}
	if n, err := st.CountClipsByAccount(ctx, alice.ID); err != nil || n != MaxClipsPerAccount {
		t.Fatalf("count after rejected upload: %d, %v", n, err)
	}
	if n, _ := st.CountClipsByAccount(ctx, bob.ID); n != 0 {
		t.Fatalf("alice's uploads counted for bob: %d", n)
	}

	// Another account still has its own slot.
	for i := 0; i < MaxClipsPerAccount; i++ {
		if _, err := st.CreateClip(ctx, bob.ID, bob.Username, fmt.Sprintf("Bob %d", i+1), "", 10, []byte("demo"), nil, nil, nil, nil, now+20+int64(i)); err != nil {
			t.Fatalf("bob clip %d: %v", i+1, err)
		}
	}
	if _, err := st.CreateClip(ctx, bob.ID, bob.Username, "Bob too many", "", 10, []byte("demo"), nil, nil, nil, nil, now+25); !errors.Is(err, ErrClipLimit) {
		t.Fatalf("bob second clip: got %v, want ErrClipLimit", err)
	}

	// Deleting one clip frees a slot again.
	if err := st.DeleteClip(ctx, ids[0], alice.ID); err != nil {
		t.Fatalf("delete: %v", err)
	}
	if _, err := st.CreateClip(ctx, alice.ID, alice.Username, "Replacement", "ctf_Mint", 10, []byte("demo"), nil, nil, nil, nil, now+30); err != nil {
		t.Fatalf("create after delete: %v", err)
	}
	if n, _ := st.CountClipsByAccount(ctx, alice.ID); n != MaxClipsPerAccount {
		t.Fatalf("count after refill: %d", n)
	}
}

// TestClipLegacyOverLimitAccountKeepsClips covers accounts that already held more clips
// than the current limit before it was lowered: their existing clips stay and still list
// and count, but every new upload is rejected until they delete down to none.
func TestClipLegacyOverLimitAccountKeepsClips(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	now := int64(1_800_000_000)
	dave, err := st.CreateAccount(ctx, "Dave", "hash", now)
	if err != nil {
		t.Fatal(err)
	}

	// Simulate two clips uploaded under the old three-clip limit by inserting them
	// directly, bypassing CreateClip's enforcement.
	var ids []int64
	for i := 0; i < 2; i++ {
		res, err := st.DB().ExecContext(ctx, `INSERT INTO clips (account_id, username, title, map_name, duration_seconds, demo, created_at, week)
			VALUES (?, ?, ?, 'ctf_Mint', 10, ?, ?, ?)`,
			dave.ID, dave.Username, fmt.Sprintf("Legacy %d", i+1), []byte("legacy demo"), now+int64(i), ISOWeek(now+int64(i)))
		if err != nil {
			t.Fatalf("insert legacy clip %d: %v", i+1, err)
		}
		id, err := res.LastInsertId()
		if err != nil {
			t.Fatal(err)
		}
		ids = append(ids, id)
	}

	if n, err := st.CountClipsByAccount(ctx, dave.ID); err != nil || n != 2 {
		t.Fatalf("legacy count: %d, %v, want 2", n, err)
	}
	listed, err := st.Clips(ctx, 50, dave.ID, ClipReporterAccount(dave.ID))
	if err != nil || len(listed) != 2 || !listed[0].Mine || !listed[1].Mine {
		t.Fatalf("legacy clips listed: %+v, %v", listed, err)
	}
	if listed[0].ID != ids[1] || listed[1].ID != ids[0] {
		t.Fatalf("legacy clips order = %v, want newest first %d, %d", clipIDs(listed), ids[1], ids[0])
	}

	// The limit is still one: an account already at or over it cannot upload.
	if _, err := st.CreateClip(ctx, dave.ID, dave.Username, "Blocked", "ctf_Mint", 10, []byte("demo"), nil, nil, nil, nil, now+10); !errors.Is(err, ErrClipLimit) {
		t.Fatalf("upload over legacy clips: got %v, want ErrClipLimit", err)
	}

	// Deleting one clip leaves one, which still fills the single slot.
	if err := st.DeleteClip(ctx, ids[0], dave.ID); err != nil {
		t.Fatalf("delete first legacy clip: %v", err)
	}
	if n, _ := st.CountClipsByAccount(ctx, dave.ID); n != 1 {
		t.Fatalf("count after one delete: %d, want 1", n)
	}
	if _, err := st.CreateClip(ctx, dave.ID, dave.Username, "Still blocked", "ctf_Mint", 10, []byte("demo"), nil, nil, nil, nil, now+20); !errors.Is(err, ErrClipLimit) {
		t.Fatalf("upload with one legacy clip left: got %v, want ErrClipLimit", err)
	}

	// Deleting the last one frees the slot again.
	if err := st.DeleteClip(ctx, ids[1], dave.ID); err != nil {
		t.Fatalf("delete second legacy clip: %v", err)
	}
	if _, err := st.CreateClip(ctx, dave.ID, dave.Username, "Finally free", "ctf_Mint", 10, []byte("demo"), nil, nil, nil, nil, now+30); err != nil {
		t.Fatalf("upload after deleting all legacy clips: %v", err)
	}
	if n, _ := st.CountClipsByAccount(ctx, dave.ID); n != 1 {
		t.Fatalf("count after refill: %d, want 1", n)
	}
}

func TestClipLimitConcurrentUploads(t *testing.T) {
	st := openTest(t)
	ctx := context.Background()
	now := int64(1_800_000_000)
	carol, err := st.CreateAccount(ctx, "Carol", "hash", now)
	if err != nil {
		t.Fatal(err)
	}
	const attempts = 10
	var wg sync.WaitGroup
	errs := make([]error, attempts)
	for i := 0; i < attempts; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			_, errs[i] = st.CreateClip(ctx, carol.ID, carol.Username, fmt.Sprintf("Rush %d", i), "ctf_Mint", 10, []byte("demo"), nil, nil, nil, nil, now+int64(i))
		}(i)
	}
	wg.Wait()
	created, limited := 0, 0
	for i, err := range errs {
		switch {
		case err == nil:
			created++
		case errors.Is(err, ErrClipLimit):
			limited++
		default:
			t.Fatalf("upload %d: unexpected error %v", i, err)
		}
	}
	if created != MaxClipsPerAccount || limited != attempts-MaxClipsPerAccount {
		t.Fatalf("concurrent uploads: created %d, limited %d", created, limited)
	}
	if created != 1 || limited != attempts-1 {
		t.Fatalf("concurrent uploads with the one-clip limit: created %d, limited %d", created, limited)
	}
	if n, err := st.CountClipsByAccount(ctx, carol.ID); err != nil || n != MaxClipsPerAccount {
		t.Fatalf("count after race: %d, %v", n, err)
	}
}

func TestClipDeleteOwnerAndReportsCascade(t *testing.T) {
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
	clip, err := st.CreateClip(ctx, alice.ID, alice.Username, "Mine", "ctf_Mint", 10, []byte("demo"), nil, nil, nil, nil, now)
	if err != nil {
		t.Fatal(err)
	}

	// Only the author can delete.
	if err := st.DeleteClip(ctx, clip.ID, bob.ID); !errors.Is(err, ErrNotClipOwner) {
		t.Fatalf("non-owner delete: %v", err)
	}
	if _, err := st.ClipByID(ctx, clip.ID); err != nil {
		t.Fatalf("clip gone after rejected delete: %v", err)
	}
	// A missing clip is reported as not found, even for its would-be owner.
	if err := st.DeleteClip(ctx, 99999, alice.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("delete missing: %v", err)
	}

	// Leave two reports on the clip, then have the owner delete it.
	if reports, removed, err := st.ReportClip(ctx, clip.ID, ClipReporterAccount(bob.ID), now+1); err != nil || reports != 1 || removed {
		t.Fatalf("report 1: %d %v %v", reports, removed, err)
	}
	if reports, removed, err := st.ReportClip(ctx, clip.ID, ClipReporterIP("203.0.113.7"), now+2); err != nil || reports != 2 || removed {
		t.Fatalf("report 2: %d %v %v", reports, removed, err)
	}
	if err := st.DeleteClip(ctx, clip.ID, alice.ID); err != nil {
		t.Fatalf("owner delete: %v", err)
	}
	if _, err := st.ClipByID(ctx, clip.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("clip still there after delete: %v", err)
	}
	if _, err := st.ClipDemo(ctx, clip.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("demo still there after delete: %v", err)
	}
	if err := st.DeleteClip(ctx, clip.ID, alice.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("second delete: %v", err)
	}
	var reportRows int
	if err := st.DB().QueryRowContext(ctx, `SELECT COUNT(*) FROM clip_reports WHERE clip_id = ?`, clip.ID).Scan(&reportRows); err != nil {
		t.Fatal(err)
	}
	if reportRows != 0 {
		t.Fatalf("reports left behind after clip delete: %d", reportRows)
	}
}

func TestClipReportAutoDeleteAndReportedFlag(t *testing.T) {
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

	clip, err := st.CreateClip(ctx, alice.ID, alice.Username, "Controversial", "ctf_Mint", 10, []byte("demo"), nil, nil, nil, nil, now)
	if err != nil {
		t.Fatal(err)
	}

	// A reporter is required.
	if _, _, err := st.ReportClip(ctx, clip.ID, "", now); !errors.Is(err, ErrClipReporter) {
		t.Fatalf("empty reporter: %v", err)
	}

	// Repeated reports from the same account count once.
	bobKey := ClipReporterAccount(bob.ID)
	if reports, removed, err := st.ReportClip(ctx, clip.ID, bobKey, now+1); err != nil || reports != 1 || removed {
		t.Fatalf("bob report: %d %v %v", reports, removed, err)
	}
	if reports, removed, err := st.ReportClip(ctx, clip.ID, bobKey, now+2); err != nil || reports != 1 || removed {
		t.Fatalf("bob duplicate: %d %v %v", reports, removed, err)
	}

	// Reported marks the clip only for the reporter and the owner never sees it.
	bobList, err := st.Clips(ctx, 50, bob.ID, bobKey)
	if err != nil || len(bobList) != 1 || !bobList[0].Reported || bobList[0].Mine {
		t.Fatalf("bob view: %+v, %v", bobList, err)
	}
	carolList, err := st.Clips(ctx, 50, carol.ID, ClipReporterAccount(carol.ID))
	if err != nil || len(carolList) != 1 || carolList[0].Reported {
		t.Fatalf("carol view: %+v, %v", carolList, err)
	}
	aliceList, err := st.Clips(ctx, 50, alice.ID, ClipReporterAccount(alice.ID))
	if err != nil || len(aliceList) != 1 || aliceList[0].Reported || !aliceList[0].Mine {
		t.Fatalf("alice view: %+v, %v", aliceList, err)
	}

	// A signed-out reporter is keyed by IP, and the same IP counts only once.
	ipKey := ClipReporterIP("203.0.113.42")
	if reports, removed, err := st.ReportClip(ctx, clip.ID, ipKey, now+3); err != nil || reports != 2 || removed {
		t.Fatalf("guest report: %d %v %v", reports, removed, err)
	}
	if reports, removed, err := st.ReportClip(ctx, clip.ID, ipKey, now+4); err != nil || reports != 2 || removed {
		t.Fatalf("guest duplicate: %d %v %v", reports, removed, err)
	}
	guestList, err := st.Clips(ctx, 50, 0, ipKey)
	if err != nil || !guestList[0].Reported {
		t.Fatalf("guest reported view: %+v, %v", guestList, err)
	}

	// The third distinct reporter removes the clip at once.
	carolKey := ClipReporterAccount(carol.ID)
	reports, removed, err := st.ReportClip(ctx, clip.ID, carolKey, now+5)
	if err != nil || reports != ClipReportThreshold || !removed {
		t.Fatalf("third report: %d %v %v", reports, removed, err)
	}
	if _, err := st.ClipByID(ctx, clip.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("clip survived third report: %v", err)
	}
	if _, err := st.ClipDemo(ctx, clip.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("demo survived third report: %v", err)
	}
	if left, err := st.Clips(ctx, 50, 0, ""); err != nil || len(left) != 0 {
		t.Fatalf("clips left after removal: %d, %v", len(left), err)
	}
	if _, _, err := st.ReportClip(ctx, clip.ID, ClipReporterAccount(alice.ID), now+6); !errors.Is(err, ErrNotFound) {
		t.Fatalf("report after removal: %v", err)
	}
	if _, _, err := st.ReportClip(ctx, 99999, bobKey, now+7); !errors.Is(err, ErrNotFound) {
		t.Fatalf("report missing clip: %v", err)
	}
}

func TestISOWeekAndBounds(t *testing.T) {
	utc := func(y int, m time.Month, d, h int) int64 {
		return time.Date(y, m, d, h, 0, 0, 0, time.UTC).Unix()
	}
	cases := []struct {
		ts   int64
		want string
	}{
		{utc(2025, time.December, 29, 0), "2026-W01"}, // Monday of ISO week 1 belongs to 2026.
		{utc(2026, time.January, 1, 12), "2026-W01"},
		{utc(2026, time.December, 23, 12), "2026-W52"},
		{utc(2026, time.December, 28, 0), "2026-W53"},
		{utc(2027, time.January, 3, 23), "2026-W53"},
		{utc(2027, time.January, 4, 0), "2027-W01"},
		{utc(2024, time.December, 30, 0), "2025-W01"},
	}
	for _, tc := range cases {
		if got := ISOWeek(tc.ts); got != tc.want {
			t.Errorf("ISOWeek(%s) = %q, want %q", time.Unix(tc.ts, 0).UTC().Format(time.RFC3339), got, tc.want)
		}
	}

	// Weeks run Monday 00:00 UTC to the next Monday 00:00 UTC.
	wednesday := utc(2026, time.December, 23, 12)
	start, end := isoWeekBounds(wednesday)
	if wantStart := utc(2026, time.December, 21, 0); start != wantStart {
		t.Errorf("week start = %s, want %s", time.Unix(start, 0).UTC(), time.Unix(wantStart, 0).UTC())
	}
	if wantEnd := utc(2026, time.December, 28, 0); end != wantEnd {
		t.Errorf("week end = %s, want %s", time.Unix(end, 0).UTC(), time.Unix(wantEnd, 0).UTC())
	}
	for _, ts := range []int64{start, start + 1, wednesday, end - 1} {
		gotStart, gotEnd := isoWeekBounds(ts)
		if gotStart != start || gotEnd != end {
			t.Errorf("isoWeekBounds(%d) = %d..%d, want %d..%d", ts, gotStart, gotEnd, start, end)
		}
	}
	if nextStart, _ := isoWeekBounds(end); nextStart != end {
		t.Errorf("the next Monday starts the next week: got %d, want %d", nextStart, end)
	}
}

func TestClipOfTheWeekDeterministic(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "gather.db")
	st, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Date(2026, time.December, 23, 12, 0, 0, 0, time.UTC).Unix() // Wednesday of 2026-W52.
	wantWeek := "2026-W52"
	start, end := isoWeekBounds(now)
	base := int64(1_800_000_000)
	alice, err := st.CreateAccount(ctx, "Alice", "hash", base)
	if err != nil {
		t.Fatal(err)
	}
	bob, err := st.CreateAccount(ctx, "Bob", "hash", base)
	if err != nil {
		t.Fatal(err)
	}
	carol, err := st.CreateAccount(ctx, "Carol", "hash", base)
	if err != nil {
		t.Fatal(err)
	}
	dave, err := st.CreateAccount(ctx, "Dave", "hash", base)
	if err != nil {
		t.Fatal(err)
	}
	erin, err := st.CreateAccount(ctx, "Erin", "hash", base)
	if err != nil {
		t.Fatal(err)
	}
	frank, err := st.CreateAccount(ctx, "Frank", "hash", base)
	if err != nil {
		t.Fatal(err)
	}

	// One clip from last week and one from next week must not take part in this week's pick.
	oldClip, err := st.CreateClip(ctx, alice.ID, alice.Username, "Last week", "ctf_Mint", 10, []byte("old"), nil, nil, nil, nil, start-3600)
	if err != nil {
		t.Fatal(err)
	}
	nextClip, err := st.CreateClip(ctx, bob.ID, bob.Username, "Next week", "ctf_Mint", 10, []byte("next"), nil, nil, nil, nil, end+3600)
	if err != nil {
		t.Fatal(err)
	}
	// Four clips created this week, one from each of four accounts (the one-clip limit).
	weekClips := make([]Clip, 0, 4)
	for i, owner := range []Account{carol, dave, erin, frank} {
		c, err := st.CreateClip(ctx, owner.ID, owner.Username, fmt.Sprintf("Week clip %d", i+1), "ctf_Mint", 10,
			[]byte("week demo"), nil, nil, nil, nil, start+int64(1000+i*1000))
		if err != nil {
			t.Fatalf("create week clip %d: %v", i+1, err)
		}
		weekClips = append(weekClips, c)
	}

	expectedClipID := func(clips []Clip) int64 {
		t.Helper()
		best := clips[0].ID
		bestScore := clipOfTheWeekScore(wantWeek, best)
		for _, c := range clips[1:] {
			score := clipOfTheWeekScore(wantWeek, c.ID)
			if score < bestScore || (score == bestScore && c.ID < best) {
				best = c.ID
				bestScore = score
			}
		}
		return best
	}

	featured, week, err := st.ClipOfTheWeek(ctx, now, 0, "")
	if err != nil {
		t.Fatal(err)
	}
	if featured == nil {
		t.Fatal("expected a featured clip this week")
	}
	if week != wantWeek {
		t.Fatalf("week = %q, want %q", week, wantWeek)
	}
	if wantID := expectedClipID(weekClips); featured.ID != wantID {
		t.Fatalf("featured clip = %d, want the smallest hash %d among %v", featured.ID, wantID, clipIDs(weekClips))
	}
	for _, excluded := range []int64{oldClip.ID, nextClip.ID} {
		if featured.ID == excluded {
			t.Fatalf("featured clip picked a clip outside this week: %d", excluded)
		}
	}

	// Stable across calls, across the week, and after reopening the database.
	repeat, _, err := st.ClipOfTheWeek(ctx, now, 0, "")
	if err != nil || repeat == nil || repeat.ID != featured.ID {
		t.Fatalf("second call: %+v, %v", repeat, err)
	}
	later, laterWeek, err := st.ClipOfTheWeek(ctx, now+2*24*60*60, 0, "")
	if err != nil || later == nil || later.ID != featured.ID || laterWeek != wantWeek {
		t.Fatalf("later in the week: %+v %q, %v", later, laterWeek, err)
	}
	if err := st.Close(); err != nil {
		t.Fatal(err)
	}
	st, err = Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	reopened, _, err := st.ClipOfTheWeek(ctx, now, 0, "")
	if err != nil || reopened == nil || reopened.ID != featured.ID {
		t.Fatalf("after reopen: %+v, %v", reopened, err)
	}

	// Viewer-dependent fields are filled for the featured clip too.
	featuredRow, err := st.ClipByID(ctx, featured.ID)
	if err != nil {
		t.Fatal(err)
	}
	ownerView, _, err := st.ClipOfTheWeek(ctx, now, featuredRow.AccountID, ClipReporterAccount(featuredRow.AccountID))
	if err != nil || ownerView == nil || !ownerView.Mine || ownerView.Reported {
		t.Fatalf("owner view of featured: %+v, %v", ownerView, err)
	}
	otherID := alice.ID
	if featuredRow.AccountID == alice.ID {
		otherID = bob.ID
	}
	otherView, _, err := st.ClipOfTheWeek(ctx, now, otherID, ClipReporterAccount(otherID))
	if err != nil || otherView == nil || otherView.Mine {
		t.Fatalf("other view of featured: %+v, %v", otherView, err)
	}

	// Deleting the featured clip excludes it and the next-smallest hash takes over.
	if err := st.DeleteClip(ctx, featured.ID, featuredRow.AccountID); err != nil {
		t.Fatalf("delete featured: %v", err)
	}
	remaining := make([]Clip, 0, len(weekClips)-1)
	for _, c := range weekClips {
		if c.ID != featured.ID {
			remaining = append(remaining, c)
		}
	}
	afterDelete, weekAfter, err := st.ClipOfTheWeek(ctx, now, 0, "")
	if err != nil {
		t.Fatal(err)
	}
	if afterDelete == nil || afterDelete.ID == featured.ID {
		t.Fatalf("featured after delete: %+v", afterDelete)
	}
	if weekAfter != wantWeek {
		t.Fatalf("week after delete = %q, want %q", weekAfter, wantWeek)
	}
	if wantID := expectedClipID(remaining); afterDelete.ID != wantID {
		t.Fatalf("featured after delete = %d, want %d among %v", afterDelete.ID, wantID, clipIDs(remaining))
	}

	// When this week has no clips, the newest clip overall is featured.
	if err := st.Close(); err != nil {
		t.Fatal(err)
	}
	fallbackPath := filepath.Join(t.TempDir(), "fallback.db")
	fb, err := Open(fallbackPath)
	if err != nil {
		t.Fatal(err)
	}
	defer fb.Close()
	fbAlice, err := fb.CreateAccount(ctx, "Alice", "hash", base)
	if err != nil {
		t.Fatal(err)
	}
	fbBob, err := fb.CreateAccount(ctx, "Bob", "hash", base)
	if err != nil {
		t.Fatal(err)
	}
	if clip, week, err := fb.ClipOfTheWeek(ctx, now, 0, ""); err != nil || clip != nil || week != wantWeek {
		t.Fatalf("empty store featured: %+v %q, %v", clip, week, err)
	}
	older, err := fb.CreateClip(ctx, fbAlice.ID, fbAlice.Username, "Older", "ctf_Mint", 10, []byte("older"), nil, nil, nil, nil, start-2*3600)
	if err != nil {
		t.Fatal(err)
	}
	newer, err := fb.CreateClip(ctx, fbBob.ID, fbBob.Username, "Newer", "ctf_Mint", 10, []byte("newer"), nil, nil, nil, nil, start-3600)
	if err != nil {
		t.Fatal(err)
	}
	fallback, week, err := fb.ClipOfTheWeek(ctx, now, 0, "")
	if err != nil || fallback == nil || fallback.ID != newer.ID || week != wantWeek {
		t.Fatalf("fallback featured: %+v %q, %v (want newest %d, not %d)", fallback, week, err, newer.ID, older.ID)
	}
}

func clipIDs(clips []Clip) []int64 {
	ids := make([]int64, 0, len(clips))
	for _, c := range clips {
		ids = append(ids, c.ID)
	}
	return ids
}

func TestClipVideoStoredBesideDemoAndVoice(t *testing.T) {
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
	dave, err := st.CreateAccount(ctx, "Dave", "hash", now)
	if err != nil {
		t.Fatal(err)
	}

	demo := []byte("SRDM demo bytes")
	voice := []byte("RIFF0000WAVEfmt voice")
	mp4 := []byte("\x00\x00\x00\x18ftypmp42\x00\x00\x00\x00mp42isom fake mp4 payload")
	avi := []byte("RIFF\x1c\x00\x00\x00AVI LIST source avi payload")
	game := []byte("RIFF\x20\x00\x00\x00WAVEfmt game audio payload")

	// A clip uploaded with a transcoded video reports has_video/video_size and serves the
	// MP4 bytes through ClipVideo without disturbing demo and voice. The original AVI and
	// game-audio WAV are stored beside it.
	clip, err := st.CreateClip(ctx, alice.ID, alice.Username, "With video", "ctf_Mint", 20, demo, voice, mp4, avi, game, now+10)
	if err != nil {
		t.Fatalf("create clip with video: %v", err)
	}
	if !clip.HasVideo || clip.VideoSize != len(mp4) || clip.HasVoice != true || clip.VoiceSize != len(voice) || clip.DemoSize != len(demo) ||
		!clip.HasSource || clip.SourceSize != len(avi) || !clip.HasGameAudio || clip.GameAudioSize != len(game) {
		t.Fatalf("created clip sizes/flags: %+v", clip)
	}
	if clip.Mine != true || clip.Reported {
		t.Fatalf("created clip viewer flags: %+v", clip)
	}

	byID, err := st.ClipByID(ctx, clip.ID)
	if err != nil || !byID.HasVideo || byID.VideoSize != len(mp4) || !byID.HasSource || byID.SourceSize != len(avi) ||
		!byID.HasGameAudio || byID.GameAudioSize != len(game) || byID.Mine {
		t.Fatalf("ClipByID with video: %+v, %v", byID, err)
	}
	listed, err := st.Clips(ctx, 50, alice.ID, ClipReporterAccount(alice.ID))
	if err != nil || len(listed) != 1 || !listed[0].HasVideo || listed[0].VideoSize != len(mp4) ||
		!listed[0].HasSource || listed[0].SourceSize != len(avi) || !listed[0].HasGameAudio || listed[0].GameAudioSize != len(game) || !listed[0].Mine {
		t.Fatalf("listed clip with video: %+v, %v", listed, err)
	}
	featured, _, err := st.ClipOfTheWeek(ctx, now+10, 0, "")
	if err != nil || featured == nil || !featured.HasVideo || featured.VideoSize != len(mp4) ||
		!featured.HasSource || featured.SourceSize != len(avi) || !featured.HasGameAudio || featured.GameAudioSize != len(game) {
		t.Fatalf("featured clip with video: %+v, %v", featured, err)
	}

	video, err := st.ClipVideo(ctx, clip.ID)
	if err != nil {
		t.Fatalf("ClipVideo: %v", err)
	}
	if string(video) != string(mp4) {
		t.Fatalf("ClipVideo bytes = %q, want %q", video, mp4)
	}
	if got, err := st.ClipDemo(ctx, clip.ID); err != nil || string(got) != string(demo) {
		t.Fatalf("ClipDemo beside video: %q, %v", got, err)
	}
	if got, err := st.ClipVoice(ctx, clip.ID); err != nil || string(got) != string(voice) {
		t.Fatalf("ClipVoice beside video: %q, %v", got, err)
	}
	source, err := st.ClipSource(ctx, clip.ID)
	if err != nil {
		t.Fatalf("ClipSource: %v", err)
	}
	if string(source) != string(avi) {
		t.Fatalf("ClipSource bytes = %q, want %q", source, avi)
	}
	gameAudio, err := st.ClipGameAudio(ctx, clip.ID)
	if err != nil {
		t.Fatalf("ClipGameAudio: %v", err)
	}
	if string(gameAudio) != string(game) {
		t.Fatalf("ClipGameAudio bytes = %q, want %q", gameAudio, game)
	}

	// A silent clip can still carry a video and its source AVI, with no game audio.
	silent, err := st.CreateClip(ctx, bob.ID, bob.Username, "Silent video", "ctf_Mint", 10, []byte("demo 2"), nil, mp4, avi, nil, now+20)
	if err != nil {
		t.Fatalf("create silent video clip: %v", err)
	}
	if !silent.HasVideo || silent.HasVoice || silent.VideoSize != len(mp4) || silent.VoiceSize != 0 ||
		!silent.HasSource || silent.SourceSize != len(avi) || silent.HasGameAudio || silent.GameAudioSize != 0 {
		t.Fatalf("silent video clip: %+v", silent)
	}
	if _, err := st.ClipVoice(ctx, silent.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("voice of silent clip: %v", err)
	}
	if _, err := st.ClipGameAudio(ctx, silent.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("game audio of silent clip: %v", err)
	}
	if got, err := st.ClipVideo(ctx, silent.ID); err != nil || string(got) != string(mp4) {
		t.Fatalf("ClipVideo of silent clip: %q, %v", got, err)
	}
	if got, err := st.ClipSource(ctx, silent.ID); err != nil || string(got) != string(avi) {
		t.Fatalf("ClipSource of silent clip: %q, %v", got, err)
	}

	// A clip uploaded without a video (and so also without a source or game audio) has
	// those flags false and no bytes.
	plain, err := st.CreateClip(ctx, carol.ID, carol.Username, "No video", "ctf_Mint", 10, []byte("demo 3"), voice, nil, nil, nil, now+30)
	if err != nil {
		t.Fatalf("create clip without video: %v", err)
	}
	if plain.HasVideo || plain.VideoSize != 0 || plain.HasSource || plain.SourceSize != 0 || plain.HasGameAudio || plain.GameAudioSize != 0 {
		t.Fatalf("clip without video reports video: %+v", plain)
	}
	if _, err := st.ClipVideo(ctx, plain.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("ClipVideo without video: %v", err)
	}
	if _, err := st.ClipSource(ctx, plain.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("ClipSource without video: %v", err)
	}
	if _, err := st.ClipGameAudio(ctx, plain.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("ClipGameAudio without game audio: %v", err)
	}

	// Game audio can be stored on its own, without a video or source.
	gameOnly, err := st.CreateClip(ctx, dave.ID, dave.Username, "Game audio only", "ctf_Mint", 10, []byte("demo 4"), nil, nil, nil, game, now+40)
	if err != nil {
		t.Fatalf("create game-audio-only clip: %v", err)
	}
	if gameOnly.HasVideo || gameOnly.HasSource || !gameOnly.HasGameAudio || gameOnly.GameAudioSize != len(game) {
		t.Fatalf("game-audio-only clip: %+v", gameOnly)
	}
	if _, err := st.ClipSource(ctx, gameOnly.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("ClipSource of game-audio-only clip: %v", err)
	}
	if got, err := st.ClipGameAudio(ctx, gameOnly.ID); err != nil || string(got) != string(game) {
		t.Fatalf("ClipGameAudio of game-audio-only clip: %q, %v", got, err)
	}

	if _, err := st.ClipVideo(ctx, 99999); !errors.Is(err, ErrNotFound) {
		t.Fatalf("ClipVideo missing clip: %v", err)
	}
	if _, err := st.ClipSource(ctx, 99999); !errors.Is(err, ErrNotFound) {
		t.Fatalf("ClipSource missing clip: %v", err)
	}
	if _, err := st.ClipGameAudio(ctx, 99999); !errors.Is(err, ErrNotFound) {
		t.Fatalf("ClipGameAudio missing clip: %v", err)
	}
	if err := st.DeleteClip(ctx, clip.ID, alice.ID); err != nil {
		t.Fatalf("delete clip with video: %v", err)
	}
	if _, err := st.ClipVideo(ctx, clip.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("ClipVideo after delete: %v", err)
	}
	if _, err := st.ClipSource(ctx, clip.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("ClipSource after delete: %v", err)
	}
	if _, err := st.ClipGameAudio(ctx, clip.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("ClipGameAudio after delete: %v", err)
	}
}

func TestClipSourceAndGameAudioMigration(t *testing.T) {
	path := filepath.Join(t.TempDir(), "gather.db")
	ctx := context.Background()
	now := int64(1_800_000_000)

	// Build a database whose clips table predates the source and game_audio columns, the
	// way it looked when only demo, voice and the transcoded video existed.
	st, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	alice, err := st.CreateAccount(ctx, "Alice", "hash", now)
	if err != nil {
		t.Fatal(err)
	}
	// Bob is the account that uploads after the migration: alice's legacy clip already
	// fills her single slot.
	bob, err := st.CreateAccount(ctx, "Bob", "hash", now)
	if err != nil {
		t.Fatal(err)
	}
	for _, stmt := range []string{
		`DROP TABLE clip_reports`,
		`DROP TABLE clips`,
		`CREATE TABLE clips (
			id               INTEGER PRIMARY KEY AUTOINCREMENT,
			account_id       INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
			username         TEXT NOT NULL,
			title            TEXT NOT NULL,
			map_name         TEXT NOT NULL DEFAULT '',
			duration_seconds INTEGER NOT NULL DEFAULT 0,
			demo             BLOB NOT NULL,
			voice            BLOB,
			video            BLOB,
			created_at       INTEGER NOT NULL,
			week             TEXT NOT NULL
		)`,
		`CREATE INDEX clips_created ON clips(created_at DESC)`,
		`CREATE INDEX clips_account ON clips(account_id)`,
	} {
		if _, err := st.DB().ExecContext(ctx, stmt); err != nil {
			t.Fatalf("%s: %v", stmt, err)
		}
	}
	res, err := st.DB().ExecContext(ctx, `INSERT INTO clips (account_id, username, title, map_name, duration_seconds, demo, voice, video, created_at, week)
		VALUES (?, 'Alice', 'Old clip', 'ctf_Mint', 10, ?, NULL, ?, ?, ?)`,
		alice.ID, []byte("old demo"), []byte("old mp4"), now, ISOWeek(now))
	if err != nil {
		t.Fatalf("insert old clip: %v", err)
	}
	oldID, err := res.LastInsertId()
	if err != nil {
		t.Fatal(err)
	}
	if err := st.Close(); err != nil {
		t.Fatal(err)
	}

	// Reopening migrates the table and keeps the old clip, whose new columns are NULL.
	st, err = Open(path)
	if err != nil {
		t.Fatalf("reopen old database: %v", err)
	}
	t.Cleanup(func() { st.Close() })
	for _, col := range []string{"source", "game_audio"} {
		has, err := columnExists(st.DB(), "clips", col)
		if err != nil {
			t.Fatal(err)
		}
		if !has {
			t.Fatalf("migrated clips table is missing column %s", col)
		}
	}
	old, err := st.ClipByID(ctx, oldID)
	if err != nil {
		t.Fatalf("old clip after migration: %v", err)
	}
	if old.HasSource || old.SourceSize != 0 || old.HasGameAudio || old.GameAudioSize != 0 || !old.HasVideo {
		t.Fatalf("old clip flags after migration: %+v", old)
	}
	if _, err := st.ClipSource(ctx, old.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("old clip source: %v", err)
	}
	if _, err := st.ClipGameAudio(ctx, old.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("old clip game audio: %v", err)
	}

	// New uploads on the migrated table store and serve source and game audio.
	avi := []byte("RIFF\x10\x00\x00\x00AVI migrated source")
	game := []byte("RIFF\x10\x00\x00\x00WAVEfmt migrated game")
	clip, err := st.CreateClip(ctx, bob.ID, bob.Username, "New clip", "ctf_Mint", 20, []byte("new demo"), nil, []byte("mp4"), avi, game, now+10)
	if err != nil {
		t.Fatalf("create clip on migrated table: %v", err)
	}
	if !clip.HasSource || clip.SourceSize != len(avi) || !clip.HasGameAudio || clip.GameAudioSize != len(game) {
		t.Fatalf("new clip on migrated table: %+v", clip)
	}
	if got, err := st.ClipSource(ctx, clip.ID); err != nil || string(got) != string(avi) {
		t.Fatalf("ClipSource after migration: %q, %v", got, err)
	}
	if got, err := st.ClipGameAudio(ctx, clip.ID); err != nil || string(got) != string(game) {
		t.Fatalf("ClipGameAudio after migration: %q, %v", got, err)
	}

	// Listing and featured carry the migrated flags and sizes too.
	listed, err := st.Clips(ctx, 50, 0, "")
	if err != nil || len(listed) != 2 {
		t.Fatalf("list after migration: %d, %v", len(listed), err)
	}
	for _, c := range listed {
		switch c.ID {
		case old.ID:
			if c.HasSource || c.HasGameAudio || !c.HasVideo {
				t.Errorf("listed old clip after migration: %+v", c)
			}
		case clip.ID:
			if !c.HasSource || c.SourceSize != len(avi) || !c.HasGameAudio || c.GameAudioSize != len(game) {
				t.Errorf("listed new clip after migration: %+v", c)
			}
		default:
			t.Errorf("unexpected clip %d", c.ID)
		}
	}
	featured, _, err := st.ClipOfTheWeek(ctx, now+10, 0, "")
	if err != nil || featured == nil {
		t.Fatalf("featured after migration: %+v, %v", featured, err)
	}
	switch featured.ID {
	case clip.ID:
		if !featured.HasSource || featured.SourceSize != len(avi) || !featured.HasGameAudio || featured.GameAudioSize != len(game) {
			t.Errorf("featured new clip after migration: %+v", featured)
		}
	case old.ID:
		if featured.HasSource || featured.HasGameAudio {
			t.Errorf("featured old clip after migration: %+v", featured)
		}
	default:
		t.Errorf("unexpected featured clip %d", featured.ID)
	}
}
