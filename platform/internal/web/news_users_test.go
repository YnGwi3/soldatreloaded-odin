package web

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"testing"
	"time"

	"soldatreloaded/platform/internal/store"
)

// ---------------------------------------------------------------------------------
// Helpers for the community news tests

func newsRequest(t *testing.T, client *http.Client, method, target, bearer string, payload []byte) (*http.Response, string) {
	t.Helper()
	var reader io.Reader
	if payload != nil {
		reader = bytes.NewReader(payload)
	}
	req, err := http.NewRequest(method, target, reader)
	if err != nil {
		t.Fatal(err)
	}
	if payload != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if bearer != "" {
		req.Header.Set("Authorization", "Bearer "+bearer)
	}
	resp, err := client.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	return resp, body(t, resp)
}

func newsJSON(t *testing.T, title, tag, body string) []byte {
	t.Helper()
	raw, err := json.Marshal(newsCreateRequest{Title: title, Tag: tag, Body: body})
	if err != nil {
		t.Fatal(err)
	}
	return raw
}

var newsItemJSONKeys = []string{
	"id", "title", "tag", "body", "date", "author", "account_id", "created_at", "official", "mine",
}

func assertNewsItemJSONKeys(t *testing.T, item map[string]json.RawMessage, where string) {
	t.Helper()
	if len(item) != len(newsItemJSONKeys) {
		t.Errorf("%s: %d fields, want %d: %v", where, len(item), len(newsItemJSONKeys), item)
	}
	for _, key := range newsItemJSONKeys {
		if _, ok := item[key]; !ok {
			t.Errorf("%s: missing field %q", where, key)
		}
	}
}

func newsTitleIndex(t *testing.T, page, title string) int {
	t.Helper()
	at := strings.Index(page, title)
	if at < 0 {
		t.Fatalf("/news page is missing %q", title)
	}
	return at
}

// ---------------------------------------------------------------------------------
// Community news in GET /api/news and the /news page

func TestNewsCommunityAPIAndPage(t *testing.T) {
	ts, _, st := newTestServer(t)
	ctx := context.Background()
	base := ts.URL
	aliceClient, alice := webRegister(t, ts, "Alice")
	bobClient, bob := webRegister(t, ts, "Bob")
	guestClient := newWebClient(t)

	// The empty database still serves the eight official items with the extended shape,
	// each with its exact UTC publication timestamp and day+hour display date.
	resp, text := newsRequest(t, ts.Client(), http.MethodGet, base+"/api/news", "", nil)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /api/news empty: %d %s", resp.StatusCode, text)
	}
	var empty newsResponse
	if err := json.Unmarshal([]byte(text), &empty); err != nil {
		t.Fatalf("decode empty news: %v: %s", err, text)
	}
	officialIDs := []int64{
		officialNewsIDBase + 7, // Nico correction and mental health note, newest
		officialNewsIDBase + 6, // Stryker's Mach return
		officialNewsIDBase + 5, // Aveh's return
		officialNewsIDBase,
		officialNewsIDBase + 1,
		officialNewsIDBase + 2,
		officialNewsIDBase + 3,
		officialNewsIDBase + 4,
	}
	if len(empty.Items) != len(officialIDs) {
		t.Fatalf("empty database has %d news items, want the %d official items", len(empty.Items), len(officialIDs))
	}
	for i, item := range empty.Items {
		if item.ID != officialIDs[i] || !item.Official || item.Author != "Soldat Reloaded" ||
			item.AccountID != 0 || item.CreatedAt <= 0 || item.Date != formatDateTime(item.CreatedAt) ||
			!strings.HasSuffix(item.Date, " UTC") || item.Mine {
			t.Errorf("empty official item %d = %+v", i, item)
		}
		if i > 0 && item.CreatedAt >= empty.Items[i-1].CreatedAt {
			t.Errorf("official news item %d is not older than item %d", i, i-1)
		}
	}

	dec22 := time.Date(2026, 12, 22, 9, 30, 0, 0, time.UTC).Unix()
	dec23 := time.Date(2026, 12, 23, 12, 0, 0, 0, time.UTC).Unix()
	aliceOld, err := st.CreateNews(ctx, alice.Account.ID, "Alice", "Community", "Alice first story", "First paragraph.\n\nSecond paragraph.", dec22)
	if err != nil {
		t.Fatal(err)
	}
	bobNew, err := st.CreateNews(ctx, bob.Account.ID, "Bob", "Announcement", "Bob big news", "Bob body.", dec23)
	if err != nil {
		t.Fatal(err)
	}
	aliceNew, err := st.CreateNews(ctx, alice.Account.ID, "Alice", "Community", "Alice newest story", "Newest body.", dec23)
	if err != nil {
		t.Fatal(err)
	}

	fetch := func(bearer string) (newsResponse, string) {
		t.Helper()
		resp, text := newsRequest(t, ts.Client(), http.MethodGet, base+"/api/news", bearer, nil)
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("GET /api/news (bearer %q): %d %s", bearer, resp.StatusCode, text)
		}
		var out newsResponse
		if err := json.Unmarshal([]byte(text), &out); err != nil {
			t.Fatalf("decode news: %v: %s", err, text)
		}
		return out, text
	}

	guest, guestText := fetch("")
	wantTitles := []string{
		"Nico is alive: a correction, Mint restored, and a word about mental health",
		"Mach is here: Soldat legend Stryker returns after 67 years and 70-plus protocols",
		"Aveh is back: Soldat legend returns after 25 years to test the new game",
		"Alice newest story",
		"Bob big news",
		"Correction: Nico is alive — our earlier memorial was wrong",
		"Alice first story",
		"Players are loving the new Soldat, rope and shurikens",
		"Cappy is back: SCTFL winner returns after 10 years away",
		"Soldat reaches peak players never seen before",
		"ctf_Mint.zip reuploaded: the old gostek were too big",
	}
	if len(guest.Items) != len(wantTitles) {
		t.Fatalf("news items = %d, want %d", len(guest.Items), len(wantTitles))
	}
	for i, want := range wantTitles {
		if guest.Items[i].Title != want {
			t.Errorf("news item %d title = %q, want %q", i, guest.Items[i].Title, want)
		}
		if i > 0 {
			prev, cur := guest.Items[i-1], guest.Items[i]
			if cur.CreatedAt > prev.CreatedAt || (cur.CreatedAt == prev.CreatedAt && cur.ID > prev.ID) {
				t.Errorf("news item %d (%d) is newer than item %d (%d)", i, cur.CreatedAt, i-1, prev.CreatedAt)
			}
		}
	}
	// Community items: real ids, author, account_id, created_at, UTC day+hour display date,
	// no official flag. They interleave with official stories by exact publication time.
	community := []struct {
		idx       int
		id        int64
		author    string
		accountID int64
		tag       string
		date      string
		createdAt int64
		title     string
		body      string
	}{
		{3, aliceNew.ID, "Alice", alice.Account.ID, "Community", "23 Dec 2026 12:00 UTC", dec23, "Alice newest story", "Newest body."},
		{4, bobNew.ID, "Bob", bob.Account.ID, "Announcement", "23 Dec 2026 12:00 UTC", dec23, "Bob big news", "Bob body."},
		{6, aliceOld.ID, "Alice", alice.Account.ID, "Community", "22 Dec 2026 09:30 UTC", dec22, "Alice first story", "First paragraph.\n\nSecond paragraph."},
	}
	for _, c := range community {
		it := guest.Items[c.idx]
		if it.ID != c.id || it.Author != c.author || it.AccountID != c.accountID || it.Tag != c.tag ||
			it.Date != c.date || it.CreatedAt != c.createdAt || it.Official || it.Mine ||
			it.Title != c.title || it.Body != c.body {
			t.Errorf("community item %d = %+v", c.idx, it)
		}
	}
	// Official items keep their ids and static metadata, now sorted among community posts.
	officialSeen := 0
	for _, it := range guest.Items {
		if !it.Official {
			continue
		}
		if officialSeen >= len(officialIDs) || it.ID != officialIDs[officialSeen] ||
			it.Author != "Soldat Reloaded" || it.AccountID != 0 || it.CreatedAt <= 0 ||
			it.Mine || it.Date != formatDateTime(it.CreatedAt) || it.Tag == "" {
			t.Errorf("official item %d = %+v", officialSeen, it)
		}
		officialSeen++
	}
	if officialSeen != len(officialIDs) {
		t.Errorf("official items = %d, want %d", officialSeen, len(officialIDs))
	}
	if guest.Week != store.ISOWeek(time.Now().Unix()) {
		t.Errorf("news week = %q, want %q", guest.Week, store.ISOWeek(time.Now().Unix()))
	}
	if guest.FeaturedClip != nil {
		t.Errorf("empty featured_clip = %+v, want null", guest.FeaturedClip)
	}

	// Backward-compatible envelope and the additive fields on every item.
	var rawEnvelope map[string]json.RawMessage
	if err := json.Unmarshal([]byte(guestText), &rawEnvelope); err != nil {
		t.Fatalf("decode raw news envelope: %v", err)
	}
	if len(rawEnvelope) != 3 {
		t.Errorf("news envelope has %d fields, want items/featured_clip/week: %v", len(rawEnvelope), rawEnvelope)
	}
	for _, key := range []string{"items", "featured_clip", "week"} {
		if _, ok := rawEnvelope[key]; !ok {
			t.Errorf("news envelope missing %q", key)
		}
	}
	if string(rawEnvelope["featured_clip"]) != "null" {
		t.Errorf("empty featured_clip raw = %s, want null", rawEnvelope["featured_clip"])
	}
	var rawItems []map[string]json.RawMessage
	if err := json.Unmarshal(rawEnvelope["items"], &rawItems); err != nil {
		t.Fatalf("decode raw news items: %v", err)
	}
	if len(rawItems) != len(wantTitles) {
		t.Fatalf("raw news items = %d, want %d", len(rawItems), len(wantTitles))
	}
	for i, item := range rawItems {
		assertNewsItemJSONKeys(t, item, fmt.Sprintf("news item %d", i))
	}

	// mine reflects the optional bearer token; an invalid token is treated as a guest.
	aliceView, _ := fetch(alice.Token)
	bobView, _ := fetch(bob.Token)
	invalidView, _ := fetch("not-a-real-token")
	wantAliceMine := []bool{false, false, false, true, false, false, true, false, false, false, false}
	wantBobMine := []bool{false, false, false, false, true, false, false, false, false, false, false}
	for i := range wantTitles {
		if aliceView.Items[i].Mine != wantAliceMine[i] {
			t.Errorf("Alice news item %d mine = %v, want %v", i, aliceView.Items[i].Mine, wantAliceMine[i])
		}
		if bobView.Items[i].Mine != wantBobMine[i] {
			t.Errorf("Bob news item %d mine = %v, want %v", i, bobView.Items[i].Mine, wantBobMine[i])
		}
		if invalidView.Items[i].Mine {
			t.Errorf("invalid bearer marked news item %d as mine", i)
		}
	}

	// --- The /news page as a guest ---
	resp = get(t, guestClient, base+"/news")
	guestPage := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /news guest: %d", resp.StatusCode)
	}
	for _, want := range []string{
		"Sign in to write news",
		`href="/login?next=%2Fnews"`,
		"Alice newest story", "Bob big news", "Alice first story",
		`href="/player/Alice"`, `href="/player/Bob"`,
		">Community<", ">Announcement<",
		"23 Dec 2026 12:00 UTC", "22 Dec 2026 09:30 UTC", "28 Dec 2026 14:00 UTC",
		"Soldat Reloaded",
		"<p>First paragraph.</p>", "<p>Second paragraph.</p>", "<p>Newest body.</p>",
		"Nico is alive: a correction, Mint restored, and a word about mental health",
		"Mach is here: Soldat legend Stryker returns after 67 years and 70-plus protocols",
		"Aveh is back: Soldat legend returns after 25 years to test the new game",
		"Correction: Nico is alive — our earlier memorial was wrong",
		"Clip of the week",
	} {
		if !strings.Contains(guestPage, want) {
			t.Errorf("guest /news missing %q", want)
		}
	}
	if strings.Contains(guestPage, `action="/news"`) {
		t.Error("guest /news shows the write-news form")
	}
	if strings.Contains(guestPage, "/delete") {
		t.Error("guest /news shows delete forms")
	}
	if strings.Contains(guestPage, "{{") || strings.Contains(guestPage, "%!") {
		t.Error("guest /news template output looks unfinished")
	}
	// Community and official items render together, newest first by day and hour.
	last := -1
	for _, title := range []string{
		"Nico is alive: a correction, Mint restored, and a word about mental health",
		"Mach is here: Soldat legend Stryker returns after 67 years and 70-plus protocols",
		"Aveh is back: Soldat legend returns after 25 years to test the new game",
		"Alice newest story", "Bob big news",
		"Correction: Nico is alive — our earlier memorial was wrong",
		"Alice first story",
		"Players are loving the new Soldat, rope and shurikens",
	} {
		at := newsTitleIndex(t, guestPage, title)
		if at <= last {
			t.Errorf("/news order wrong at %q", title)
		}
		last = at
	}

	// --- The /news page signed in: write form and delete forms only on own items ---
	resp = get(t, aliceClient, base+"/news")
	alicePage := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /news Alice: %d", resp.StatusCode)
	}
	for _, want := range []string{
		`id="write-news"`, `action="/news"`, `name="title"`, `name="tag"`, `name="body"`,
		"Write news", "Publish news", "Posting as <strong>Alice</strong>",
		fmt.Sprintf(`action="/news/%d/delete"`, aliceNew.ID),
		fmt.Sprintf(`action="/news/%d/delete"`, aliceOld.ID),
		"Yours",
	} {
		if !strings.Contains(alicePage, want) {
			t.Errorf("Alice /news missing %q", want)
		}
	}
	if strings.Contains(alicePage, fmt.Sprintf(`action="/news/%d/delete"`, bobNew.ID)) {
		t.Error("Alice /news shows a delete form for Bob's item")
	}
	if strings.Contains(alicePage, "Sign in to write news") {
		t.Error("signed-in /news still shows the guest sign-in prompt")
	}

	resp = get(t, bobClient, base+"/news")
	bobPage := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /news Bob: %d", resp.StatusCode)
	}
	if !strings.Contains(bobPage, fmt.Sprintf(`action="/news/%d/delete"`, bobNew.ID)) {
		t.Error("Bob /news is missing his own delete form")
	}
	if strings.Contains(bobPage, fmt.Sprintf(`action="/news/%d/delete"`, aliceNew.ID)) {
		t.Error("Bob /news shows a delete form for Alice's item")
	}
}

// ---------------------------------------------------------------------------------
// POST /api/news: auth, validation and the created item

func TestNewsAPICreateValidationAndAuth(t *testing.T) {
	ts, _, st := newTestServer(t)
	ctx := context.Background()
	base := ts.URL
	alice := registerAccount(t, ts, "Alice", "correct horse battery")
	bob := registerAccount(t, ts, "Bob", "correct horse battery")

	post := func(bearer string, payload []byte) (*http.Response, string) {
		t.Helper()
		return newsRequest(t, ts.Client(), http.MethodPost, base+"/api/news", bearer, payload)
	}

	// Auth is required.
	resp, text := post("", newsJSON(t, "Valid title", "Community", "Valid body."))
	if resp.StatusCode != http.StatusUnauthorized || !strings.Contains(text, "sign in") {
		t.Errorf("create without bearer: %d %s", resp.StatusCode, text)
	}
	resp, _ = post("not-a-real-token", newsJSON(t, "Valid title", "Community", "Valid body."))
	if resp.StatusCode != http.StatusUnauthorized {
		t.Errorf("create with bad bearer: %d", resp.StatusCode)
	}

	// Validation: every rejected post is a 400 and creates nothing.
	bad := []struct {
		name     string
		payload  []byte
		wantText string
	}{
		{"malformed JSON", []byte("{"), "JSON"},
		{"unknown field", []byte(`{"title":"Valid title","tag":"Community","body":"Valid body.","likes":3}`), "title, tag and body"},
		{"trailing data", append(newsJSON(t, "Valid title", "Community", "Valid body."), []byte(` {"x":1}`)...), "one JSON object"},
		{"title too short", newsJSON(t, "ab", "Community", "Valid body."), "title must be 3 to 100"},
		{"title too long", newsJSON(t, strings.Repeat("x", 101), "Community", "Valid body."), "title must be 3 to 100"},
		{"title too long in runes", newsJSON(t, strings.Repeat("é", 101), "Community", "Valid body."), "title must be 3 to 100"},
		{"tag too long", newsJSON(t, "Valid title", strings.Repeat("t", 25), "Valid body."), "tag must be at most 24"},
		{"tag too long in runes", newsJSON(t, "Valid title", strings.Repeat("é", 25), "Valid body."), "tag must be at most 24"},
		{"body blank", newsJSON(t, "Valid title", "Community", "   "), "body must be 1 to 4000"},
		{"body too long", newsJSON(t, "Valid title", "Community", strings.Repeat("b", 4001)), "body must be 1 to 4000"},
		{"body too long in runes", newsJSON(t, "Valid title", "Community", strings.Repeat("é", 4001)), "body must be 1 to 4000"},
	}
	for _, tc := range bad {
		resp, text := post(alice.Token, tc.payload)
		if resp.StatusCode != http.StatusBadRequest {
			t.Errorf("%s: status %d, want 400: %s", tc.name, resp.StatusCode, text)
		}
		if !strings.Contains(text, tc.wantText) {
			t.Errorf("%s: error %q does not mention %q", tc.name, text, tc.wantText)
		}
	}
	if count, err := st.NewsCount(ctx); err != nil || count != 0 {
		t.Fatalf("rejected posts created %d news rows (%v), want 0", count, err)
	}

	// First post: trimming, tag default, CRLF normalisation and Mine=true for the author.
	resp, text = post(alice.Token, newsJSON(t, "  Hello world  ", "   ", "  First paragraph.\r\n\r\nSecond paragraph.  "))
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("create news: status %d: %s", resp.StatusCode, text)
	}
	var created struct {
		Item newsItem `json:"item"`
	}
	if err := json.Unmarshal([]byte(text), &created); err != nil {
		t.Fatalf("decode created news: %v: %s", err, text)
	}
	w1 := created.Item
	if w1.ID <= 0 || w1.Title != "Hello world" || w1.Tag != "Community" ||
		w1.Body != "First paragraph.\n\nSecond paragraph." || w1.Author != "Alice" ||
		w1.AccountID != alice.Account.ID || w1.Official || !w1.Mine || w1.CreatedAt <= 0 ||
		w1.Date != formatDateTime(w1.CreatedAt) {
		t.Fatalf("created news = %+v", w1)
	}
	var rawEnvelope map[string]json.RawMessage
	if err := json.Unmarshal([]byte(text), &rawEnvelope); err != nil {
		t.Fatal(err)
	}
	if len(rawEnvelope) != 1 {
		t.Errorf("create response has %d fields, want just item: %v", len(rawEnvelope), rawEnvelope)
	}
	var rawItem map[string]json.RawMessage
	if err := json.Unmarshal(rawEnvelope["item"], &rawItem); err != nil {
		t.Fatal(err)
	}
	assertNewsItemJSONKeys(t, rawItem, "created news item")

	// Second post: the minimum title/body lengths and an explicit tag.
	resp, text = post(bob.Token, newsJSON(t, "abc", "Announcement", "x"))
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("create minimum news: status %d: %s", resp.StatusCode, text)
	}
	var createdMin struct {
		Item newsItem `json:"item"`
	}
	if err := json.Unmarshal([]byte(text), &createdMin); err != nil {
		t.Fatal(err)
	}
	if createdMin.Item.Title != "abc" || createdMin.Item.Tag != "Announcement" || createdMin.Item.Body != "x" ||
		createdMin.Item.Author != "Bob" || createdMin.Item.AccountID != bob.Account.ID ||
		createdMin.Item.Official || !createdMin.Item.Mine {
		t.Errorf("created minimum news = %+v", createdMin.Item)
	}

	// Third post: exact rune limits (100-char title, 24-char trimmed tag, 4000-char body),
	// all multi-byte so byte-length checks would wrongly reject them.
	title100 := strings.Repeat("é", 100)
	tag24 := strings.Repeat("t", 24)
	body4000 := strings.Repeat("é", 4000)
	resp, text = post(alice.Token, newsJSON(t, title100, "  "+tag24+"  ", body4000))
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("create max-length news: status %d: %s", resp.StatusCode, text)
	}
	var createdMax struct {
		Item newsItem `json:"item"`
	}
	if err := json.Unmarshal([]byte(text), &createdMax); err != nil {
		t.Fatal(err)
	}
	if createdMax.Item.Title != title100 || createdMax.Item.Tag != tag24 || createdMax.Item.Body != body4000 {
		t.Errorf("created max-length news has wrong trimmed text: title=%d tag=%d body=%d runes",
			len([]rune(createdMax.Item.Title)), len([]rune(createdMax.Item.Tag)), len([]rune(createdMax.Item.Body)))
	}

	if count, err := st.NewsCount(ctx); err != nil || count != 3 {
		t.Fatalf("news count after creates = %d, %v; want 3", count, err)
	}

	// The created items appear newest first in the API, with mine set for their authors.
	resp, text = newsRequest(t, ts.Client(), http.MethodGet, base+"/api/news", alice.Token, nil)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /api/news after creates: %d %s", resp.StatusCode, text)
	}
	var board newsResponse
	if err := json.Unmarshal([]byte(text), &board); err != nil {
		t.Fatalf("decode news after creates: %v: %s", err, text)
	}
	if len(board.Items) != 11 {
		t.Fatalf("news after creates = %d items, want 11", len(board.Items))
	}
	if board.Items[0].Title != title100 || board.Items[1].Title != "abc" || board.Items[2].Title != "Hello world" {
		t.Errorf("news order after creates = %q, %q, %q", board.Items[0].Title, board.Items[1].Title, board.Items[2].Title)
	}
	if !board.Items[0].Mine || board.Items[1].Mine || !board.Items[2].Mine {
		t.Errorf("Alice mine flags after creates = %v, %v, %v; want true, false, true",
			board.Items[0].Mine, board.Items[1].Mine, board.Items[2].Mine)
	}
}

// ---------------------------------------------------------------------------------
// DELETE /api/news/{id}: auth, ownership, missing and official ids

func TestNewsAPIDeleteOwnership(t *testing.T) {
	ts, _, st := newTestServer(t)
	ctx := context.Background()
	base := ts.URL
	alice := registerAccount(t, ts, "Alice", "correct horse battery")
	bob := registerAccount(t, ts, "Bob", "correct horse battery")
	now := time.Now().Unix()
	aliceItem, err := st.CreateNews(ctx, alice.Account.ID, "Alice", "Community", "Alice story", "Alice body.", now)
	if err != nil {
		t.Fatal(err)
	}
	bobItem, err := st.CreateNews(ctx, bob.Account.ID, "Bob", "Community", "Bob story", "Bob body.", now+1)
	if err != nil {
		t.Fatal(err)
	}
	del := func(bearer, id string) (*http.Response, string) {
		t.Helper()
		return newsRequest(t, ts.Client(), http.MethodDelete, base+"/api/news/"+id, bearer, nil)
	}
	aliceID := fmt.Sprint(aliceItem.ID)

	// Auth required.
	if resp, text := del("", aliceID); resp.StatusCode != http.StatusUnauthorized || !strings.Contains(text, "sign in") {
		t.Errorf("delete without bearer: %d %s", resp.StatusCode, text)
	}
	if resp, _ := del("not-a-real-token", aliceID); resp.StatusCode != http.StatusUnauthorized {
		t.Errorf("delete with bad bearer: %d", resp.StatusCode)
	}

	// A non-owner gets 403 and the item stays.
	resp, text := del(bob.Token, aliceID)
	if resp.StatusCode != http.StatusForbidden || !strings.Contains(text, "own") {
		t.Errorf("non-owner delete: %d %s", resp.StatusCode, text)
	}
	if count, err := st.NewsCount(ctx); err != nil || count != 2 {
		t.Fatalf("news after non-owner delete = %d, %v; want 2", count, err)
	}

	// Missing, official, invalid and non-positive ids are 404.
	for _, id := range []string{"999999", "1000001", "1000005", "notanid", "0", "-1"} {
		resp, _ := del(alice.Token, id)
		if resp.StatusCode != http.StatusNotFound {
			t.Errorf("delete %q: status %d, want 404", id, resp.StatusCode)
		}
	}

	// The owner gets 204 and the row is gone; a second delete is 404.
	resp, text = del(alice.Token, aliceID)
	if resp.StatusCode != http.StatusNoContent || text != "" {
		t.Errorf("owner delete: status %d body %q, want 204 and empty body", resp.StatusCode, text)
	}
	if count, err := st.NewsCount(ctx); err != nil || count != 1 {
		t.Fatalf("news after owner delete = %d, %v; want 1", count, err)
	}
	if resp, _ := del(alice.Token, aliceID); resp.StatusCode != http.StatusNotFound {
		t.Errorf("second owner delete: status %d, want 404", resp.StatusCode)
	}
	rows, err := st.ListNews(ctx, 10, 0)
	if err != nil || len(rows) != 1 || rows[0].ID != bobItem.ID {
		t.Fatalf("news after owner delete = %+v, %v; want only Bob's item %d", rows, err, bobItem.ID)
	}
}

// ---------------------------------------------------------------------------------
// Website /news form: login, CSRF, validation, escaping, delete ownership

func TestNewsWebsiteFormAndDelete(t *testing.T) {
	ts, _, st := newTestServer(t)
	ctx := context.Background()
	base := ts.URL
	aliceClient, alice := webRegister(t, ts, "Alice")
	bobClient, _ := webRegister(t, ts, "Bob")
	guest := newWebClient(t)

	postForm := func(client *http.Client, path string, form url.Values) (*http.Response, string) {
		t.Helper()
		resp, err := client.PostForm(base+path, form)
		if err != nil {
			t.Fatal(err)
		}
		return resp, body(t, resp)
	}
	csrfOf := func(page string) string {
		t.Helper()
		m := csrfField.FindStringSubmatch(page)
		if len(m) != 2 {
			t.Fatalf("page has no csrf field")
		}
		return m[1]
	}
	follow := func(client *http.Client, resp *http.Response) string {
		t.Helper()
		loc := resp.Header.Get("Location")
		if loc == "" {
			t.Fatalf("redirect has no Location (status %d)", resp.StatusCode)
		}
		if strings.HasPrefix(loc, "/") {
			loc = base + loc
		}
		r := get(t, client, loc)
		page := body(t, r)
		if r.StatusCode != http.StatusOK {
			t.Fatalf("GET %s: %d", loc, r.StatusCode)
		}
		return page
	}

	// Guests see the sign-in link and no write form.
	resp := get(t, guest, base+"/news")
	guestPage := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /news guest: %d", resp.StatusCode)
	}
	for _, want := range []string{"Sign in to write news", `href="/login?next=%2Fnews"`} {
		if !strings.Contains(guestPage, want) {
			t.Errorf("guest /news missing %q", want)
		}
	}
	if strings.Contains(guestPage, `action="/news"`) {
		t.Error("guest /news shows the write-news form")
	}
	// A guest POST is bounced to the login page with next=/news.
	resp, _ = postForm(guest, "/news", url.Values{"title": {"Guest title"}, "tag": {"Community"}, "body": {"Guest body."}})
	if resp.StatusCode != http.StatusSeeOther || resp.Header.Get("Location") != "/login?next=%2Fnews" {
		t.Errorf("guest POST /news: status %d location %q", resp.StatusCode, resp.Header.Get("Location"))
	}

	// Signed in: the write form carries a CSRF token; a wrong token is a 400.
	resp = get(t, aliceClient, base+"/news")
	alicePage := body(t, resp)
	csrf := csrfOf(alicePage)
	resp, _ = postForm(aliceClient, "/news", url.Values{
		"csrf": {"wrong"}, "title": {"A valid title"}, "tag": {"Community"}, "body": {"A valid body."},
	})
	if resp.StatusCode != http.StatusBadRequest {
		t.Errorf("POST /news bad csrf: status %d, want 400", resp.StatusCode)
	}
	if count, err := st.NewsCount(ctx); err != nil || count != 0 {
		t.Fatalf("bad csrf created %d rows (%v), want 0", count, err)
	}

	// Validation errors redirect back to /news with the error query param.
	resp, _ = postForm(aliceClient, "/news", url.Values{
		"csrf": {csrf}, "title": {"ab"}, "tag": {"Community"}, "body": {"Valid body."},
	})
	if resp.StatusCode != http.StatusSeeOther {
		t.Fatalf("POST /news invalid: status %d, want 303", resp.StatusCode)
	}
	if loc := resp.Header.Get("Location"); !strings.HasPrefix(loc, "/news?error=") {
		t.Errorf("POST /news invalid location = %q, want /news?error=...", loc)
	}
	errorPage := follow(aliceClient, resp)
	for _, want := range []string{"form-error", "title must be 3 to 100 characters"} {
		if !strings.Contains(errorPage, want) {
			t.Errorf("/news error page missing %q", want)
		}
	}
	if count, err := st.NewsCount(ctx); err != nil || count != 0 {
		t.Fatalf("invalid form created %d rows (%v), want 0", count, err)
	}

	// A valid submission with markup in the title/body is stored as text, redirected with
	// a notice, and rendered escaped with the author link and the delete form.
	title := "Alice <b>news</b>"
	bodyText := "Hello <script>alert(1)</script>\n\nSecond & last"
	resp, _ = postForm(aliceClient, "/news", url.Values{
		"csrf": {csrf}, "title": {title}, "tag": {""}, "body": {bodyText},
	})
	if resp.StatusCode != http.StatusSeeOther {
		t.Fatalf("POST /news valid: status %d, want 303", resp.StatusCode)
	}
	if loc := resp.Header.Get("Location"); !strings.HasPrefix(loc, "/news?notice=") {
		t.Errorf("POST /news valid location = %q, want /news?notice=...", loc)
	}
	publishedPage := follow(aliceClient, resp)
	rows, err := st.ListNews(ctx, 10, 0)
	if err != nil || len(rows) != 1 {
		t.Fatalf("news rows after form post = %+v, %v; want 1", rows, err)
	}
	item := rows[0]
	if item.Title != title || item.Body != bodyText || item.Tag != "Community" || item.Author != "Alice" || item.AccountID != alice.Account.ID {
		t.Errorf("stored news = %+v", item)
	}
	for _, want := range []string{
		"form-notice", "News published.",
		"Alice &lt;b&gt;news&lt;/b&gt;",
		"Hello &lt;script&gt;alert(1)&lt;/script&gt;",
		"Second &amp; last",
		`href="/player/Alice"`,
		">Community<",
		"Yours",
		fmt.Sprintf(`action="/news/%d/delete"`, item.ID),
	} {
		if !strings.Contains(publishedPage, want) {
			t.Errorf("published /news missing %q", want)
		}
	}
	if strings.Contains(publishedPage, "<script>alert(1)</script>") || strings.Contains(publishedPage, "<b>news</b>") {
		t.Error("published /news contains unescaped user markup")
	}
	if count, err := st.NewsCount(ctx); err != nil || count != 1 {
		t.Fatalf("news after valid form post = %d, %v; want 1", count, err)
	}

	// Another signed-in player sees the story but no delete form, and cannot delete it.
	resp = get(t, bobClient, base+"/news")
	bobPage := body(t, resp)
	if strings.Contains(bobPage, fmt.Sprintf(`action="/news/%d/delete"`, item.ID)) {
		t.Error("Bob's /news shows Alice's delete form")
	}
	if strings.Contains(bobPage, ">Yours<") {
		t.Error("Bob's /news marks Alice's story as Yours")
	}
	bobCSRF := csrfOf(bobPage)
	resp, _ = postForm(bobClient, fmt.Sprintf("/news/%d/delete", item.ID), url.Values{"csrf": {bobCSRF}})
	if resp.StatusCode != http.StatusSeeOther {
		t.Fatalf("Bob delete Alice's news: status %d, want 303", resp.StatusCode)
	}
	if loc := resp.Header.Get("Location"); !strings.HasPrefix(loc, "/news?error=") {
		t.Errorf("Bob delete location = %q, want /news?error=...", loc)
	}
	deniedPage := follow(bobClient, resp)
	if !strings.Contains(deniedPage, "You can only delete your own news.") {
		t.Error("Bob's redirect page is missing the ownership error")
	}
	if count, err := st.NewsCount(ctx); err != nil || count != 1 {
		t.Fatalf("news after Bob's delete attempt = %d, %v; want 1", count, err)
	}

	// Wrong CSRF on delete is a 400 and leaves the item alone.
	resp, _ = postForm(aliceClient, fmt.Sprintf("/news/%d/delete", item.ID), url.Values{"csrf": {"wrong"}})
	if resp.StatusCode != http.StatusBadRequest {
		t.Errorf("delete with bad csrf: status %d, want 400", resp.StatusCode)
	}
	if count, err := st.NewsCount(ctx); err != nil || count != 1 {
		t.Fatalf("bad csrf delete changed news count to %d (%v), want 1", count, err)
	}

	// The owner deletes with the session CSRF and is redirected back with a notice.
	resp, _ = postForm(aliceClient, fmt.Sprintf("/news/%d/delete", item.ID), url.Values{"csrf": {csrf}})
	if resp.StatusCode != http.StatusSeeOther {
		t.Fatalf("owner form delete: status %d, want 303", resp.StatusCode)
	}
	if loc := resp.Header.Get("Location"); !strings.HasPrefix(loc, "/news?notice=") {
		t.Errorf("owner form delete location = %q, want /news?notice=...", loc)
	}
	deletedPage := follow(aliceClient, resp)
	for _, want := range []string{"News item deleted.", "Nico is alive: a correction, Mint restored, and a word about mental health"} {
		if !strings.Contains(deletedPage, want) {
			t.Errorf("/news after delete missing %q", want)
		}
	}
	if strings.Contains(deletedPage, "Alice &lt;b&gt;news&lt;/b&gt;") {
		t.Error("/news still shows the deleted story")
	}
	if count, err := st.NewsCount(ctx); err != nil || count != 0 {
		t.Fatalf("news after owner form delete = %d, %v; want 0", count, err)
	}

	// Deleting a missing id, an official id or a non-numeric id redirects with an error.
	for _, path := range []string{
		"/news/999999/delete",
		"/news/1000001/delete",
		"/news/notanid/delete",
	} {
		resp, _ = postForm(aliceClient, path, url.Values{"csrf": {csrf}})
		if resp.StatusCode != http.StatusSeeOther {
			t.Errorf("POST %s: status %d, want 303", path, resp.StatusCode)
			continue
		}
		if loc := resp.Header.Get("Location"); !strings.HasPrefix(loc, "/news?error=") {
			t.Errorf("POST %s location = %q, want /news?error=...", path, loc)
			continue
		}
		page := follow(aliceClient, resp)
		if !strings.Contains(page, "no longer exists") {
			t.Errorf("POST %s redirect page missing the not-found error", path)
		}
	}

	// Guests cannot delete either: they are sent to the login page.
	resp, _ = postForm(guest, fmt.Sprintf("/news/%d/delete", item.ID), url.Values{})
	if resp.StatusCode != http.StatusSeeOther || resp.Header.Get("Location") != "/login?next=%2Fnews" {
		t.Errorf("guest POST /news/{id}/delete: status %d location %q", resp.StatusCode, resp.Header.Get("Location"))
	}
}
