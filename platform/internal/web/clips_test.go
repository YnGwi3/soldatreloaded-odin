package web

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"soldatreloaded/platform/internal/store"
)

// ---------------------------------------------------------------------------------
// Helpers for the clip and news tests

func clipRequest(t *testing.T, method, target, bearer string, payload []byte) (*http.Response, string) {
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
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	return resp, body(t, resp)
}

func clipJSONPayload(t *testing.T, title, mapName string, duration int, demo, voice []byte) []byte {
	t.Helper()
	req := clipUploadRequest{Title: title, Map: mapName, DurationSeconds: duration}
	if demo != nil {
		req.DemoBase64 = base64.StdEncoding.EncodeToString(demo)
	}
	if voice != nil {
		req.VoiceBase64 = base64.StdEncoding.EncodeToString(voice)
	}
	raw, err := json.Marshal(req)
	if err != nil {
		t.Fatal(err)
	}
	return raw
}

func clipVideoJSONPayload(t *testing.T, title, mapName string, duration int, demo, voice, video []byte, startMS int) []byte {
	t.Helper()
	return clipVideoJSONPayloadWithGame(t, title, mapName, duration, demo, voice, nil, video, startMS)
}

// clipVideoJSONPayloadWithGame is clipVideoJSONPayload plus the optional game-audio WAV.
func clipVideoJSONPayloadWithGame(t *testing.T, title, mapName string, duration int, demo, voice, game, video []byte, startMS int) []byte {
	t.Helper()
	req := clipUploadRequest{Title: title, Map: mapName, DurationSeconds: duration, VideoStartMS: startMS}
	if demo != nil {
		req.DemoBase64 = base64.StdEncoding.EncodeToString(demo)
	}
	if voice != nil {
		req.VoiceBase64 = base64.StdEncoding.EncodeToString(voice)
	}
	if game != nil {
		req.GameAudioBase64 = base64.StdEncoding.EncodeToString(game)
	}
	if video != nil {
		req.VideoBase64 = base64.StdEncoding.EncodeToString(video)
	}
	raw, err := json.Marshal(req)
	if err != nil {
		t.Fatal(err)
	}
	return raw
}

// clipTestAVI builds bytes that pass the upload's MJPEG AVI check: a RIFF header with a
// little-endian size and "AVI " at bytes 8..12, followed by payload bytes. The stub
// transcoder does not parse the contents; real ffmpeg tests generate their own AVI.
// clipVideoJSONPayloadWithMP4 is clipVideoJSONPayloadWithGame plus the client's own
// encoded MP4 (mp4_base64).
func clipVideoJSONPayloadWithMP4(t *testing.T, title, mapName string, duration int, demo, voice, game, video, mp4 []byte, startMS int) []byte {
	t.Helper()
	req := clipUploadRequest{Title: title, Map: mapName, DurationSeconds: duration, VideoStartMS: startMS}
	if demo != nil {
		req.DemoBase64 = base64.StdEncoding.EncodeToString(demo)
	}
	if voice != nil {
		req.VoiceBase64 = base64.StdEncoding.EncodeToString(voice)
	}
	if game != nil {
		req.GameAudioBase64 = base64.StdEncoding.EncodeToString(game)
	}
	if video != nil {
		req.VideoBase64 = base64.StdEncoding.EncodeToString(video)
	}
	if mp4 != nil {
		req.MP4Base64 = base64.StdEncoding.EncodeToString(mp4)
	}
	raw, err := json.Marshal(req)
	if err != nil {
		t.Fatal(err)
	}
	return raw
}

func clipTestAVI(payload ...string) []byte {
	body := strings.Join(payload, "|")
	b := make([]byte, 12, 12+len(body))
	copy(b[0:4], "RIFF")
	size := uint32(len(body) + 4)
	b[4], b[5], b[6], b[7] = byte(size), byte(size>>8), byte(size>>16), byte(size>>24)
	copy(b[8:12], "AVI ")
	return append(b, body...)
}

// clipVideoRequest sends a GET/HEAD (usually with a Range header) and returns the raw
// bytes, so partial-content responses can be compared exactly.
func clipVideoRequest(t *testing.T, method, target string, headers map[string]string) (*http.Response, []byte) {
	t.Helper()
	req, err := http.NewRequest(method, target, nil)
	if err != nil {
		t.Fatal(err)
	}
	for name, value := range headers {
		req.Header.Set(name, value)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatal(err)
	}
	return resp, raw
}

func clipUploadOK(t *testing.T, base, bearer, title, mapName string, duration int, demo, voice []byte) store.Clip {
	t.Helper()
	resp, text := clipRequest(t, http.MethodPost, base+"/api/clips", bearer, clipJSONPayload(t, title, mapName, duration, demo, voice))
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("upload %q: status %d: %s", title, resp.StatusCode, text)
	}
	var out clipUploadResponse
	if err := json.Unmarshal([]byte(text), &out); err != nil {
		t.Fatalf("upload %q: decode: %v: %s", title, err, text)
	}
	return out.Clip
}

func clipList(t *testing.T, base, bearer, query string) clipListResponse {
	t.Helper()
	resp, text := clipRequest(t, http.MethodGet, base+"/api/clips"+query, bearer, nil)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("list clips %q: status %d: %s", query, resp.StatusCode, text)
	}
	var out clipListResponse
	if err := json.Unmarshal([]byte(text), &out); err != nil {
		t.Fatalf("list clips %q: decode: %v: %s", query, err, text)
	}
	return out
}

func clipFeatured(t *testing.T, base, bearer string) clipFeaturedResponse {
	t.Helper()
	resp, text := clipRequest(t, http.MethodGet, base+"/api/clips/featured", bearer, nil)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("featured clip: status %d: %s", resp.StatusCode, text)
	}
	var out clipFeaturedResponse
	if err := json.Unmarshal([]byte(text), &out); err != nil {
		t.Fatalf("featured clip: decode: %v: %s", err, text)
	}
	return out
}

func clipReportAPI(t *testing.T, base, bearer string, id int64) (int, clipReportResponse, string) {
	t.Helper()
	resp, text := clipRequest(t, http.MethodPost, fmt.Sprintf("%s/api/clips/%d/report", base, id), bearer, nil)
	var out clipReportResponse
	if resp.StatusCode == http.StatusOK {
		if err := json.Unmarshal([]byte(text), &out); err != nil {
			t.Fatalf("report clip %d: decode: %v: %s", id, err, text)
		}
	}
	return resp.StatusCode, out, text
}

var clipJSONKeys = []string{
	"id", "title", "author", "account_id", "map", "duration_seconds", "created_at", "week",
	"demo_size", "voice_size", "video_size", "source_size", "game_audio_size",
	"has_voice", "has_video", "has_source", "has_game_audio", "mine", "reported",
}

func assertClipJSONKeys(t *testing.T, raw json.RawMessage, where string) {
	t.Helper()
	var obj map[string]json.RawMessage
	if err := json.Unmarshal(raw, &obj); err != nil {
		t.Fatalf("%s: not a JSON object: %v", where, err)
	}
	if len(obj) != len(clipJSONKeys) {
		t.Errorf("%s: %d fields, want %d: %v", where, len(obj), len(clipJSONKeys), obj)
	}
	for _, key := range clipJSONKeys {
		if _, ok := obj[key]; !ok {
			t.Errorf("%s: missing field %q", where, key)
		}
	}
}

func clipReportCountInDB(t *testing.T, st *store.Store, id int64) int {
	t.Helper()
	var n int
	if err := st.DB().QueryRow(`SELECT COUNT(*) FROM clip_reports WHERE clip_id = ?`, id).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func clipRowCountInDB(t *testing.T, st *store.Store, id int64) int {
	t.Helper()
	var n int
	if err := st.DB().QueryRow(`SELECT COUNT(*) FROM clips WHERE id = ?`, id).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func clipVideoLengthInDB(t *testing.T, st *store.Store, id int64) int {
	t.Helper()
	var n int
	if err := st.DB().QueryRow(`SELECT COALESCE(length(video), 0) FROM clips WHERE id = ?`, id).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func clipSourceLengthInDB(t *testing.T, st *store.Store, id int64) int {
	t.Helper()
	var n int
	if err := st.DB().QueryRow(`SELECT COALESCE(length(source), 0) FROM clips WHERE id = ?`, id).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func clipGameAudioLengthInDB(t *testing.T, st *store.Store, id int64) int {
	t.Helper()
	var n int
	if err := st.DB().QueryRow(`SELECT COALESCE(length(game_audio), 0) FROM clips WHERE id = ?`, id).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

// ---------------------------------------------------------------------------------
// News: API contract and the /news page

func TestNewsAPIAndPage(t *testing.T) {
	ts, _, _ := newTestServer(t)
	guest := newWebClient(t)
	base := ts.URL
	wantWeek := store.ISOWeek(time.Now().Unix())

	// --- GET /api/news with no clips uploaded ---
	resp, text := clipRequest(t, http.MethodGet, base+"/api/news", "", nil)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /api/news: status %d: %s", resp.StatusCode, text)
	}
	if ct := resp.Header.Get("Content-Type"); !strings.Contains(ct, "application/json") {
		t.Errorf("news content type = %q", ct)
	}
	var news newsResponse
	if err := json.Unmarshal([]byte(text), &news); err != nil {
		t.Fatalf("decode news: %v: %s", err, text)
	}
	if len(news.Items) != 8 {
		t.Fatalf("news items = %d, want 8", len(news.Items))
	}
	if news.FeaturedClip != nil {
		t.Errorf("empty database: featured_clip = %+v, want null", news.FeaturedClip)
	}
	if news.Week != wantWeek {
		t.Errorf("news week = %q, want %q", news.Week, wantWeek)
	}

	// The original news-item fields are still present (community news adds more fields
	// additively); featured_clip is present as null.
	var rawNews struct {
		Items        []map[string]json.RawMessage `json:"items"`
		FeaturedClip json.RawMessage              `json:"featured_clip"`
		Week         string                       `json:"week"`
	}
	if err := json.Unmarshal([]byte(text), &rawNews); err != nil {
		t.Fatalf("decode raw news: %v: %s", err, text)
	}
	if string(rawNews.FeaturedClip) != "null" {
		t.Errorf("featured_clip raw = %s, want null", rawNews.FeaturedClip)
	}
	if len(rawNews.Items) != 8 {
		t.Fatalf("raw news items = %d", len(rawNews.Items))
	}
	for i, item := range rawNews.Items {
		if len(item) < 5 {
			t.Errorf("news item %d has %d fields, want at least the 5 original fields: %v", i+1, len(item), item)
		}
		for _, key := range []string{"id", "title", "tag", "body", "date"} {
			if _, ok := item[key]; !ok {
				t.Errorf("news item %d missing %q", i+1, key)
			}
		}
	}

	// The eight supplied stories, including the Nico correction and mental health note,
	// Stryker's Mach return, Aveh's return and the ctf_Mint.zip fix.
	combined := strings.ToLower(func() string {
		var b strings.Builder
		for _, item := range news.Items {
			b.WriteString(item.Title + "\n" + item.Tag + "\n" + item.Date + "\n" + item.Body + "\n")
		}
		return b.String()
	}())
	for _, want := range []string{
		"nico is alive", "attempted suicide", "mental health", "findahelpline.com",
		"restored ctf_mint to its original assets", "not a memorial",
		"stryker", "belgium", "67 years", "more than 70", "mach protocol",
		"aveh", "25 years", "feedback", "ai slop",
		"our earlier memorial was wrong", "message about mental health",
		"reuploaded ctf_mint", "rope", "shuriken", "cappy", "sctfl", "10 years",
		"inactivity", "level is untouched", "peak player", "never seen before",
		"ctf_mint.zip", "gostek were too big",
	} {
		if !strings.Contains(combined, want) {
			t.Errorf("news content is missing %q", want)
		}
	}
	if news.Items[0].Title != "Nico is alive: a correction, Mint restored, and a word about mental health" {
		t.Errorf("first news title = %q", news.Items[0].Title)
	}
	// The official ids keep the older stories' numbers; the newest items are 1000008
	// (Nico correction and mental health), 1000007 (Mach) and 1000006 (Aveh).
	officialIDs := []int64{1000008, 1000007, 1000006, 1000001, 1000002, 1000003, 1000004, 1000005}
	seenIDs := make(map[int64]bool, len(news.Items))
	for i, item := range news.Items {
		if item.ID != officialIDs[i] {
			t.Errorf("news item %d has id %d, want %d", i+1, item.ID, officialIDs[i])
		}
		if seenIDs[item.ID] {
			t.Errorf("news item %d repeats id %d", i+1, item.ID)
		}
		seenIDs[item.ID] = true
		if strings.TrimSpace(item.Title) == "" || strings.TrimSpace(item.Tag) == "" ||
			strings.TrimSpace(item.Body) == "" || strings.TrimSpace(item.Date) == "" {
			t.Errorf("news item %d has an empty field: %+v", item.ID, item)
		}
		if strings.ContainsAny(item.Body, "<>") {
			t.Errorf("news item %d body contains markup characters", item.ID)
		}
		if !strings.Contains(item.Body, "\n\n") {
			t.Errorf("news item %d body is not split into paragraphs", item.ID)
		}
	}

	// --- The /news page as a guest ---
	resp = get(t, guest, base+"/news")
	newsHTML := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /news: status %d", resp.StatusCode)
	}
	for _, want := range []string{
		"<title>News — Soldat Reloaded</title>",
		`<a href="/news" aria-current="page">News</a>`,
		"Nico is alive: a correction, Mint restored, and a word about mental health",
		"Correction: Nico is alive — our earlier memorial was wrong",
		"28 Dec 2026 14:00 UTC",
		"<p>We owe you a correction",
		"Players are loving the new Soldat, rope and shurikens",
		"Cappy is back: SCTFL winner returns after 10 years away",
		"Soldat reaches peak players never seen before",
		"ctf_Mint.zip reuploaded: the old gostek were too big",
		`href="/clips"`,
		"Browse all clips",
		"Clip of the week",
		"No clip of the week yet",
	} {
		if !strings.Contains(newsHTML, want) {
			t.Errorf("/news missing %q", want)
		}
	}
	if strings.Contains(newsHTML, "{{") || strings.Contains(newsHTML, "%!") {
		t.Error("/news template output looks unfinished")
	}
	if strings.Contains(newsHTML, "<script>alert") {
		t.Error("/news contains unescaped script markup")
	}

	// --- With a clip uploaded, the featured clip appears in the API and on the page ---
	alice := registerAccount(t, ts, "Alice", "correct horse battery")
	clip := clipUploadOK(t, base, alice.Token, "Nico's best Mint cap", "ctf_Mint", 15,
		[]byte("SRDM-news-demo"), []byte("RIFF0000WAVEfmt "))

	resp, text = clipRequest(t, http.MethodGet, base+"/api/news", "", nil)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /api/news with clip: status %d: %s", resp.StatusCode, text)
	}
	if err := json.Unmarshal([]byte(text), &news); err != nil {
		t.Fatalf("decode news with clip: %v: %s", err, text)
	}
	if news.FeaturedClip == nil {
		t.Fatal("featured_clip is null with a clip uploaded")
	}
	if news.FeaturedClip.ID != clip.ID || news.FeaturedClip.Title != "Nico's best Mint cap" ||
		news.FeaturedClip.Author != "Alice" || news.FeaturedClip.Map != "ctf_Mint" ||
		news.FeaturedClip.HasVoice != true || news.FeaturedClip.Mine || news.FeaturedClip.Reported {
		t.Errorf("guest featured_clip = %+v", news.FeaturedClip)
	}
	if news.FeaturedClip.HasSource || news.FeaturedClip.SourceSize != 0 || news.FeaturedClip.HasGameAudio || news.FeaturedClip.GameAudioSize != 0 {
		t.Errorf("plain featured_clip reports source/game audio: %+v", news.FeaturedClip)
	}
	if news.Week != wantWeek {
		t.Errorf("news week with clip = %q, want %q", news.Week, wantWeek)
	}
	var rawNewsWithClip struct {
		FeaturedClip json.RawMessage `json:"featured_clip"`
	}
	if err := json.Unmarshal([]byte(text), &rawNewsWithClip); err != nil {
		t.Fatal(err)
	}
	assertClipJSONKeys(t, rawNewsWithClip.FeaturedClip, "news featured_clip")

	// The owner's bearer token marks the featured clip as theirs.
	resp, text = clipRequest(t, http.MethodGet, base+"/api/news", alice.Token, nil)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /api/news with bearer: status %d: %s", resp.StatusCode, text)
	}
	if err := json.Unmarshal([]byte(text), &news); err != nil {
		t.Fatal(err)
	}
	if news.FeaturedClip == nil || !news.FeaturedClip.Mine || news.FeaturedClip.Reported {
		t.Errorf("owner featured_clip = %+v", news.FeaturedClip)
	}

	resp = get(t, guest, base+"/news")
	newsHTML = body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /news with clip: status %d", resp.StatusCode)
	}
	for _, want := range []string{
		"Clip of the week",
		"Nico&#39;s best Mint cap",
		`href="/player/Alice"`,
		fmt.Sprintf(`href="/api/clips/%d/demo"`, clip.ID),
		fmt.Sprintf(`href="/api/clips/%d/voice"`, clip.ID),
		"Mint",
	} {
		if !strings.Contains(newsHTML, want) {
			t.Errorf("/news with clip missing %q", want)
		}
	}
	if strings.Contains(newsHTML, "No clip of the week yet") {
		t.Error("/news still shows the empty featured state with a clip uploaded")
	}
}

// ---------------------------------------------------------------------------------
// Clip API: upload validation, max 1, listing, featured, downloads and the /clips page

// TestClipUploadLimits pins the upload limits and checks that the worst-case request (a
// 128 MiB video, a 32 MiB MP4, 10 MiB of game audio, 8 MiB of voice and a 6 MiB demo, all
// base64-encoded) still fits under the 256 MiB request body cap.
func TestClipUploadLimits(t *testing.T) {
	if maxClipVideoBytes != 128<<20 {
		t.Errorf("maxClipVideoBytes = %d, want 128 MiB", maxClipVideoBytes)
	}
	if maxClipUploadBody != 256<<20 {
		t.Errorf("maxClipUploadBody = %d, want 256 MiB", maxClipUploadBody)
	}
	if clipUploadDeadline != 10*time.Minute {
		t.Errorf("clipUploadDeadline = %s, want 10m", clipUploadDeadline)
	}
	encoded := base64.StdEncoding.EncodedLen(maxClipVideoBytes) +
		base64.StdEncoding.EncodedLen(maxClipMP4Bytes) +
		base64.StdEncoding.EncodedLen(maxClipGameAudioBytes) +
		base64.StdEncoding.EncodedLen(maxClipVoiceBytes) +
		base64.StdEncoding.EncodedLen(maxClipDemoBytes)
	const envelope = 4 << 10 // JSON field names, punctuation and the small fields
	if encoded+envelope > maxClipUploadBody {
		t.Errorf("worst-case base64 payloads take %d bytes (+%d envelope), over the %d-byte request cap", encoded, envelope, maxClipUploadBody)
	}
}

func TestClipAPIUploadListAndDownload(t *testing.T) {
	ts, _, _ := newTestServer(t)
	base := ts.URL
	aliceClient, aliceAuth := webRegister(t, ts, "Alice")
	bob := registerAccount(t, ts, "Bob", "correct horse battery")
	carol := registerAccount(t, ts, "Carol", "correct horse battery")
	wantWeek := store.ISOWeek(time.Now().Unix())

	if aliceAuth.Token == "" || aliceClient == nil {
		t.Fatal("alice was not registered")
	}

	validDemo := []byte("SRDM-demo")
	wav := []byte("RIFF\x24\x00\x00\x00WAVEfmt data")

	// --- Auth is required to upload ---
	resp, text := clipRequest(t, http.MethodPost, base+"/api/clips", "", clipJSONPayload(t, "No auth", "", 10, validDemo, nil))
	if resp.StatusCode != http.StatusUnauthorized || !strings.Contains(text, "sign in") {
		t.Errorf("upload without bearer: %d %s", resp.StatusCode, text)
	}
	resp, text = clipRequest(t, http.MethodPost, base+"/api/clips", "not-a-real-token", clipJSONPayload(t, "Bad auth", "", 10, validDemo, nil))
	if resp.StatusCode != http.StatusUnauthorized {
		t.Errorf("upload with bad bearer: %d %s", resp.StatusCode, text)
	}

	// --- Validation: every bad upload is rejected with 400 and creates nothing ---
	bad := []struct {
		name       string
		payload    []byte
		wantStatus int
		wantText   string
	}{
		{"malformed JSON", []byte("{"), http.StatusBadRequest, "JSON"},
		{"empty title", clipJSONPayload(t, "", "Mint", 10, validDemo, nil), http.StatusBadRequest, "title"},
		{"blank title", clipJSONPayload(t, "   ", "Mint", 10, validDemo, nil), http.StatusBadRequest, "title"},
		{"title too long", clipJSONPayload(t, strings.Repeat("x", 81), "", 10, validDemo, nil), http.StatusBadRequest, "title"},
		{"map too long", clipJSONPayload(t, "T", strings.Repeat("m", 65), 10, validDemo, nil), http.StatusBadRequest, "map"},
		{"duration zero", clipJSONPayload(t, "T", "", 0, validDemo, nil), http.StatusBadRequest, "duration_seconds"},
		{"duration too long", clipJSONPayload(t, "T", "", 121, validDemo, nil), http.StatusBadRequest, "duration_seconds"},
		{"empty demo", clipJSONPayload(t, "T", "", 10, nil, nil), http.StatusBadRequest, "demo_base64"},
		{"invalid demo base64", []byte(`{"title":"T","map":"","duration_seconds":10,"demo_base64":"***not-base64***"}`), http.StatusBadRequest, "demo_base64"},
		{"invalid voice base64", []byte(`{"title":"T","map":"","duration_seconds":10,"demo_base64":"` + base64.StdEncoding.EncodeToString(validDemo) + `","voice_base64":"***"}`), http.StatusBadRequest, "voice_base64"},
		{"voice not RIFF", clipJSONPayload(t, "T", "", 10, validDemo, []byte("OggS not a wav")), http.StatusBadRequest, "RIFF"},
		{"trailing object", append(clipJSONPayload(t, "T", "", 10, validDemo, nil), []byte(` {"x":1}`)...), http.StatusBadRequest, "one JSON object"},
	}
	for _, tc := range bad {
		resp, text := clipRequest(t, http.MethodPost, base+"/api/clips", aliceAuth.Token, tc.payload)
		if resp.StatusCode != tc.wantStatus {
			t.Errorf("%s: status %d, want %d: %s", tc.name, resp.StatusCode, tc.wantStatus, text)
		}
		if !strings.Contains(text, tc.wantText) {
			t.Errorf("%s: error %q does not mention %q", tc.name, text, tc.wantText)
		}
	}

	// Oversized decoded payloads and the 256 MiB request cap.
	bigDemo := make([]byte, maxClipDemoBytes+1)
	bigDemo[0] = 'R'
	resp, text = clipRequest(t, http.MethodPost, base+"/api/clips", aliceAuth.Token, clipJSONPayload(t, "Big demo", "", 10, bigDemo, nil))
	if resp.StatusCode != http.StatusBadRequest || !strings.Contains(text, "demo_base64 is too large") {
		t.Errorf("oversized demo: %d %s", resp.StatusCode, text)
	}
	bigVoice := make([]byte, maxClipVoiceBytes+1)
	copy(bigVoice, "RIFF")
	resp, text = clipRequest(t, http.MethodPost, base+"/api/clips", aliceAuth.Token, clipJSONPayload(t, "Big voice", "", 10, validDemo, bigVoice))
	if resp.StatusCode != http.StatusBadRequest || !strings.Contains(text, "voice_base64 is too large") {
		t.Errorf("oversized voice: %d %s", resp.StatusCode, text)
	}
	// A body just past the request cap, built in one allocation: one lone base64 field
	// overflows it, so the upload is rejected with 413 before any payload is decoded or
	// stored. The body is only slightly larger than the cap itself.
	const hugePrefix = `{"title":"x","map":"","duration_seconds":10,"demo_base64":"`
	const hugeSuffix = `"}`
	huge := make([]byte, len(hugePrefix)+maxClipUploadBody+1024+len(hugeSuffix))
	copy(huge, hugePrefix)
	for i := len(hugePrefix); i < len(huge)-len(hugeSuffix); i++ {
		huge[i] = 'A'
	}
	copy(huge[len(huge)-len(hugeSuffix):], hugeSuffix)
	resp, text = clipRequest(t, http.MethodPost, base+"/api/clips", aliceAuth.Token, huge)
	if resp.StatusCode != http.StatusRequestEntityTooLarge || !strings.Contains(text, "256 MiB") {
		t.Errorf("oversized request body: %d %s", resp.StatusCode, text)
	}
	if got := clipList(t, base, aliceAuth.Token, ""); len(got.Clips) != 0 || got.Uploaded != 0 {
		t.Fatalf("rejected uploads created clips: %+v", got)
	}

	// --- Upload 1: the full shape with voice ---
	demo1 := []byte("SRDM-ALICE-ONE")
	before := time.Now().Unix()
	resp, uploadText := clipRequest(t, http.MethodPost, base+"/api/clips", aliceAuth.Token,
		clipJSONPayload(t, "Mint clutch", "ctf_Mint", 12, demo1, wav))
	after := time.Now().Unix()
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("upload 1: status %d: %s", resp.StatusCode, uploadText)
	}
	var uploadEnvelope map[string]json.RawMessage
	if err := json.Unmarshal([]byte(uploadText), &uploadEnvelope); err != nil {
		t.Fatalf("upload 1: decode envelope: %v: %s", err, uploadText)
	}
	if len(uploadEnvelope) != 1 {
		t.Errorf("upload response fields = %v, want only clip", uploadEnvelope)
	}
	assertClipJSONKeys(t, uploadEnvelope["clip"], "upload response clip")
	var upload clipUploadResponse
	if err := json.Unmarshal([]byte(uploadText), &upload); err != nil {
		t.Fatalf("upload 1: decode: %v: %s", err, uploadText)
	}
	clip1 := upload.Clip
	if clip1.ID <= 0 || clip1.Title != "Mint clutch" || clip1.Author != "Alice" ||
		clip1.AccountID != aliceAuth.Account.ID || clip1.Map != "ctf_Mint" || clip1.DurationSeconds != 12 {
		t.Errorf("upload 1 clip = %+v", clip1)
	}
	if clip1.CreatedAt < before || clip1.CreatedAt > after {
		t.Errorf("upload 1 created_at = %d, want within %d..%d", clip1.CreatedAt, before, after)
	}
	if clip1.Week != store.ISOWeek(clip1.CreatedAt) || clip1.Week != wantWeek {
		t.Errorf("upload 1 week = %q, want %q", clip1.Week, wantWeek)
	}
	if clip1.DemoSize != len(demo1) || clip1.VoiceSize != len(wav) || !clip1.HasVoice || !clip1.Mine || clip1.Reported ||
		clip1.HasSource || clip1.SourceSize != 0 || clip1.HasGameAudio || clip1.GameAudioSize != 0 {
		t.Errorf("upload 1 sizes/flags = %+v", clip1)
	}

	// --- Upload 2 (bob): 80-character (not byte) title, empty map, minimum duration, no voice ---
	unicodeTitle := strings.Repeat("é", 80)
	clip2 := clipUploadOK(t, base, bob.Token, unicodeTitle, "", 1, []byte("SRDM-BOB-TWO"), nil)
	if clip2.Title != unicodeTitle || clip2.Map != "" || clip2.DurationSeconds != 1 ||
		clip2.HasVoice || clip2.VoiceSize != 0 || clip2.DemoSize != len("SRDM-BOB-TWO") || !clip2.Mine ||
		clip2.HasSource || clip2.SourceSize != 0 || clip2.HasGameAudio || clip2.GameAudioSize != 0 {
		t.Errorf("upload 2 clip = %+v", clip2)
	}

	// --- Upload 3 (carol): 64-character map and maximum duration ---
	longMap := strings.Repeat("m", 64)
	clip3 := clipUploadOK(t, base, carol.Token, "Third clip", longMap, 120, []byte("SRDM-CAROL-THREE"), nil)

	// --- Max 1 clip per account: alice's second is rejected with a helpful 409 ---
	resp, text = clipRequest(t, http.MethodPost, base+"/api/clips", aliceAuth.Token,
		clipJSONPayload(t, "Second clip", "ctf_Mint", 10, []byte("demo"), nil))
	if resp.StatusCode != http.StatusConflict {
		t.Fatalf("second upload: status %d, want 409: %s", resp.StatusCode, text)
	}
	lower := strings.ToLower(text)
	for _, want := range []string{"maximum", "1", "delete", "1 clip", "the maximum is 1"} {
		if !strings.Contains(lower, want) {
			t.Errorf("409 error %q does not mention %q", text, want)
		}
	}
	if strings.Contains(lower, "1 clips") {
		t.Errorf("409 error has plural grammar for the one-clip limit: %q", text)
	}

	// --- GET /api/clips as a guest ---
	resp, listText := clipRequest(t, http.MethodGet, base+"/api/clips", "", nil)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /api/clips: status %d: %s", resp.StatusCode, listText)
	}
	var rawList struct {
		Clips        []json.RawMessage `json:"clips"`
		Featured     json.RawMessage   `json:"featured"`
		Week         string            `json:"week"`
		MaxPerPlayer int               `json:"max_per_player"`
		Uploaded     int               `json:"uploaded"`
	}
	if err := json.Unmarshal([]byte(listText), &rawList); err != nil {
		t.Fatalf("GET /api/clips: decode raw: %v: %s", err, listText)
	}
	if len(rawList.Clips) != 3 {
		t.Fatalf("guest clip list = %d clips, want 3", len(rawList.Clips))
	}
	assertClipJSONKeys(t, rawList.Clips[0], "list clip")
	assertClipJSONKeys(t, rawList.Featured, "list featured")
	if rawList.Week != wantWeek || rawList.MaxPerPlayer != 1 || rawList.Uploaded != 0 {
		t.Errorf("list envelope: week %q max %d uploaded %d", rawList.Week, rawList.MaxPerPlayer, rawList.Uploaded)
	}
	var guestList clipListResponse
	if err := json.Unmarshal([]byte(listText), &guestList); err != nil {
		t.Fatal(err)
	}
	wantOrder := []int64{clip3.ID, clip2.ID, clip1.ID}
	for i, wantID := range wantOrder {
		if guestList.Clips[i].ID != wantID {
			t.Errorf("guest list[%d] = %d, want %d (newest first)", i, guestList.Clips[i].ID, wantID)
		}
	}
	for _, c := range guestList.Clips {
		if c.Mine || c.Reported {
			t.Errorf("guest clip state = %+v", c)
		}
	}
	if guestList.Featured == nil {
		t.Fatal("list featured is null with clips present")
	}
	if guestList.Featured.ID != clip1.ID && guestList.Featured.ID != clip2.ID && guestList.Featured.ID != clip3.ID {
		t.Errorf("featured clip = %d, not one of this week's clips", guestList.Featured.ID)
	}

	// Featured endpoint agrees with the list and is stable across calls.
	featured := clipFeatured(t, base, "")
	if featured.Clip == nil || featured.Clip.ID != guestList.Featured.ID || featured.Week != wantWeek {
		t.Errorf("featured = %+v, list featured = %+v", featured, guestList.Featured)
	}
	again := clipFeatured(t, base, "")
	if again.Clip == nil || again.Clip.ID != featured.Clip.ID {
		t.Errorf("featured is not stable: %+v then %+v", featured.Clip, again.Clip)
	}
	if strings.Contains(featured.Clip.Author, "account:") || strings.Contains(featured.Clip.Author, "ip:") {
		t.Errorf("featured clip leaks a reporter key: %q", featured.Clip.Author)
	}

	// --- Listing with tokens: uploaded count and mine ---
	aliceList := clipList(t, base, aliceAuth.Token, "")
	if aliceList.Uploaded != 1 || len(aliceList.Clips) != 3 {
		t.Errorf("alice list: uploaded %d clips %d, want 1 and 3", aliceList.Uploaded, len(aliceList.Clips))
	}
	for _, c := range aliceList.Clips {
		if c.Mine != (c.ID == clip1.ID) {
			t.Errorf("alice list: clip %d mine = %v, want %v", c.ID, c.Mine, c.ID == clip1.ID)
		}
	}
	bobList := clipList(t, base, bob.Token, "")
	if bobList.Uploaded != 1 || len(bobList.Clips) != 3 {
		t.Errorf("bob list: uploaded %d clips %d, want 1 and 3", bobList.Uploaded, len(bobList.Clips))
	}
	for _, c := range bobList.Clips {
		if c.Mine != (c.ID == clip2.ID) {
			t.Errorf("bob list: clip %d mine = %v, want %v", c.ID, c.Mine, c.ID == clip2.ID)
		}
	}
	// An invalid bearer token is treated as signed out, not an error.
	badTokenList := clipList(t, base, "not-a-real-token", "")
	if badTokenList.Uploaded != 0 || len(badTokenList.Clips) != 3 {
		t.Errorf("bad token list: uploaded %d clips %d", badTokenList.Uploaded, len(badTokenList.Clips))
	}
	for _, c := range badTokenList.Clips {
		if c.Mine {
			t.Errorf("bad token sees mine on clip %d", c.ID)
		}
	}
	// The owner's featured view marks mine when it is their clip, and another account's
	// view does not.
	ownerToken := aliceAuth.Token
	if guestList.Featured.ID == clip2.ID {
		ownerToken = bob.Token
	} else if guestList.Featured.ID == clip3.ID {
		ownerToken = carol.Token
	}
	ownerFeatured := clipFeatured(t, base, ownerToken)
	if ownerFeatured.Clip == nil || !ownerFeatured.Clip.Mine || ownerFeatured.Clip.Reported {
		t.Errorf("owner featured = %+v", ownerFeatured.Clip)
	}
	otherToken := aliceAuth.Token
	if ownerToken == aliceAuth.Token {
		otherToken = bob.Token
	}
	if otherFeatured := clipFeatured(t, base, otherToken); otherFeatured.Clip == nil || otherFeatured.Clip.Mine {
		t.Errorf("non-owner featured = %+v, want mine false", otherFeatured.Clip)
	}

	// --- ?limit= is applied and clamped ---
	if one := clipList(t, base, "", "?limit=1"); len(one.Clips) != 1 || one.Clips[0].ID != clip3.ID {
		t.Errorf("limit=1: %+v", one.Clips)
	}
	if two := clipList(t, base, "", "?limit=2"); len(two.Clips) != 2 {
		t.Errorf("limit=2: %d clips", len(two.Clips))
	}
	for _, q := range []string{"?limit=0", "?limit=abc", "?limit=999"} {
		if got := clipList(t, base, "", q); len(got.Clips) != 3 {
			t.Errorf("%s: %d clips, want all 3", q, len(got.Clips))
		}
	}

	// --- Downloads: raw bytes, content types and attachment filenames ---
	resp, gotDemo := clipRequest(t, http.MethodGet, fmt.Sprintf("%s/api/clips/%d/demo", base, clip1.ID), "", nil)
	if resp.StatusCode != http.StatusOK || gotDemo != string(demo1) {
		t.Errorf("demo download: status %d, bytes %q", resp.StatusCode, gotDemo)
	}
	if ct := resp.Header.Get("Content-Type"); ct != "application/octet-stream" {
		t.Errorf("demo content type = %q", ct)
	}
	if cd := resp.Header.Get("Content-Disposition"); !strings.Contains(cd, "attachment") || !strings.Contains(cd, fmt.Sprintf("clip-%d.srdm", clip1.ID)) {
		t.Errorf("demo content disposition = %q", cd)
	}
	resp, gotVoice := clipRequest(t, http.MethodGet, fmt.Sprintf("%s/api/clips/%d/voice", base, clip1.ID), "", nil)
	if resp.StatusCode != http.StatusOK || gotVoice != string(wav) {
		t.Errorf("voice download: status %d, bytes %q", resp.StatusCode, gotVoice)
	}
	if ct := resp.Header.Get("Content-Type"); ct != "audio/wav" {
		t.Errorf("voice content type = %q", ct)
	}
	if cd := resp.Header.Get("Content-Disposition"); !strings.Contains(cd, "attachment") || !strings.Contains(cd, fmt.Sprintf("clip-%d.wav", clip1.ID)) {
		t.Errorf("voice content disposition = %q", cd)
	}
	if resp, got := clipRequest(t, http.MethodGet, fmt.Sprintf("%s/api/clips/%d/demo", base, clip2.ID), "", nil); resp.StatusCode != http.StatusOK || got != "SRDM-BOB-TWO" {
		t.Errorf("demo download without voice: %d %q", resp.StatusCode, got)
	}
	if resp, text := clipRequest(t, http.MethodGet, fmt.Sprintf("%s/api/clips/%d/voice", base, clip2.ID), "", nil); resp.StatusCode != http.StatusNotFound {
		t.Errorf("voice for voice-less clip: %d %s", resp.StatusCode, text)
	}
	// Clips uploaded without a video have no source AVI or game-audio WAV to serve.
	for _, target := range []string{
		fmt.Sprintf("%s/api/clips/%d/source", base, clip1.ID),
		fmt.Sprintf("%s/api/clips/%d/game", base, clip1.ID),
		fmt.Sprintf("%s/api/clips/%d/source", base, clip2.ID),
		fmt.Sprintf("%s/api/clips/%d/game", base, clip2.ID),
	} {
		if resp, text := clipRequest(t, http.MethodGet, target, "", nil); resp.StatusCode != http.StatusNotFound {
			t.Errorf("GET %s: %d %s", target, resp.StatusCode, text)
		}
	}
	for _, target := range []string{
		fmt.Sprintf("%s/api/clips/%d/demo", base, 99999),
		fmt.Sprintf("%s/api/clips/%d/voice", base, 99999),
		fmt.Sprintf("%s/api/clips/%d/source", base, 99999),
		fmt.Sprintf("%s/api/clips/%d/game", base, 99999),
		base + "/api/clips/abc/demo",
		base + "/api/clips/abc/voice",
		base + "/api/clips/abc/source",
		base + "/api/clips/abc/game",
	} {
		if resp, text := clipRequest(t, http.MethodGet, target, "", nil); resp.StatusCode != http.StatusNotFound {
			t.Errorf("GET %s: %d %s", target, resp.StatusCode, text)
		}
	}

	// --- The /clips page as a guest ---
	guest := newWebClient(t)
	resp = get(t, guest, base+"/clips")
	clipsHTML := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /clips: status %d", resp.StatusCode)
	}
	for _, want := range []string{
		"<title>Clips — Soldat Reloaded</title>",
		`<a href="/clips" aria-current="page">Clips</a>`,
		"3 clips from the community, newest first.",
		"Mint clutch", unicodeTitle, "Third clip",
		`href="/player/Alice"`,
		"Mint", "12s", "1s", "120s",
		formatDate(clip1.CreatedAt),
		"Clip of the week",
		fmt.Sprintf(`href="/api/clips/%d/demo"`, clip1.ID),
		fmt.Sprintf(`href="/api/clips/%d/voice"`, clip1.ID),
		fmt.Sprintf(`action="/clips/%d/report"`, clip1.ID),
		fmt.Sprintf(`action="/clips/%d/report"`, clip2.ID),
		fmt.Sprintf(`action="/clips/%d/report"`, clip3.ID),
		`name="csrf"`,
		"Sign in",
		"Each player can have up to 1 clip at a time.",
		"up to 1 clip",
	} {
		if !strings.Contains(clipsHTML, want) {
			t.Errorf("/clips (guest) missing %q", want)
		}
	}
	if strings.Contains(clipsHTML, "/delete") {
		t.Error("/clips (guest) shows delete forms")
	}
	if strings.Contains(clipsHTML, "No clips yet") {
		t.Error("/clips (guest) shows the empty state with clips uploaded")
	}
	if strings.Contains(clipsHTML, "{{") || strings.Contains(clipsHTML, "%!") {
		t.Error("/clips template output looks unfinished")
	}

	// The owner's signed-in view has delete forms and the upload allowance.
	resp = get(t, aliceClient, base+"/clips")
	aliceHTML := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /clips (alice): status %d", resp.StatusCode)
	}
	if !strings.Contains(aliceHTML, fmt.Sprintf(`action="/clips/%d/delete"`, clip1.ID)) {
		t.Errorf("/clips (alice) missing delete form for her clip %d", clip1.ID)
	}
	for _, id := range []int64{clip2.ID, clip3.ID} {
		if strings.Contains(aliceHTML, fmt.Sprintf(`action="/clips/%d/delete"`, id)) {
			t.Errorf("/clips (alice) shows a delete form for clip %d she does not own", id)
		}
	}
	for _, want := range []string{"<strong>1 of 1</strong>", "Yours", "Delete"} {
		if !strings.Contains(aliceHTML, want) {
			t.Errorf("/clips (alice) missing %q", want)
		}
	}
}

// ---------------------------------------------------------------------------------
// Reports, auto-delete, owner delete and the freed upload slots

func TestClipAPIReportDeleteAndLimitFreed(t *testing.T) {
	ts, _, st := newTestServer(t)
	base := ts.URL
	alice := registerAccount(t, ts, "Alice", "correct horse battery")
	bob := registerAccount(t, ts, "Bob", "correct horse battery")
	carol := registerAccount(t, ts, "Carol", "correct horse battery")

	// One clip per account (the limit): the report flow runs on alice's clip, the owner
	// delete on bob's, and carol's clip stays put throughout.
	clipA := clipUploadOK(t, base, alice.Token, "Report me", "ctf_Mint", 10, []byte("demo A"), nil)
	clipB := clipUploadOK(t, base, bob.Token, "Delete me", "ctf_Mint", 10, []byte("demo B"), nil)
	clipC := clipUploadOK(t, base, carol.Token, "Keep me", "ctf_Mint", 10, []byte("demo C"), nil)

	// --- Reports: guests are keyed by IP, accounts by id; duplicates count once ---
	status, report, text := clipReportAPI(t, base, "", clipA.ID)
	if status != http.StatusOK || report.Reports != 1 || report.Removed {
		t.Fatalf("guest report: %d %+v %s", status, report, text)
	}
	var reportKeys map[string]json.RawMessage
	if err := json.Unmarshal([]byte(text), &reportKeys); err != nil {
		t.Fatalf("report response not JSON: %v: %s", err, text)
	}
	if len(reportKeys) != 2 {
		t.Errorf("report response fields = %v, want only reports and removed", reportKeys)
	}
	for _, leak := range []string{"account:", "ip:", "127.0.0.1", "Alice", "Bob"} {
		if strings.Contains(text, leak) {
			t.Errorf("report response leaks reporter identity %q: %s", leak, text)
		}
	}
	if status, report, _ := clipReportAPI(t, base, "", clipA.ID); status != http.StatusOK || report.Reports != 1 || report.Removed {
		t.Errorf("duplicate guest report: %d %+v", status, report)
	}

	// Reported is visible to the guest who reported and to bob after he reports, not to carol.
	guestReported := clipList(t, base, "", "")
	foundReported := false
	for _, c := range guestReported.Clips {
		if c.ID == clipA.ID {
			foundReported = true
			if !c.Reported || c.Mine {
				t.Errorf("guest view of reported clip: %+v", c)
			}
		}
	}
	if !foundReported {
		t.Fatal("reported clip missing from guest list")
	}
	carolBefore := clipList(t, base, carol.Token, "")
	for _, c := range carolBefore.Clips {
		if c.ID == clipA.ID && c.Reported {
			t.Error("carol sees reported=true though she has not reported")
		}
	}

	if status, report, text := clipReportAPI(t, base, bob.Token, clipA.ID); status != http.StatusOK || report.Reports != 2 || report.Removed {
		t.Fatalf("bob report: %d %+v %s", status, report, text)
	}
	// A second report from bob does not add another report.
	if status, report, _ := clipReportAPI(t, base, bob.Token, clipA.ID); status != http.StatusOK || report.Reports != 2 || report.Removed {
		t.Errorf("bob duplicate report: %d %+v", status, report)
	}
	bobView := clipList(t, base, bob.Token, "")
	for _, c := range bobView.Clips {
		if c.ID == clipA.ID && !c.Reported {
			t.Error("bob does not see reported=true on the clip he reported")
		}
		if c.ID != clipA.ID && c.Reported {
			t.Errorf("bob sees reported=true on clip %d he did not report", c.ID)
		}
	}
	aliceView := clipList(t, base, alice.Token, "")
	for _, c := range aliceView.Clips {
		if c.ID == clipA.ID && c.Reported {
			t.Error("alice sees reported=true on her own clip that she did not report")
		}
	}

	// The third distinct reporter removes the clip at once.
	status, report, text = clipReportAPI(t, base, carol.Token, clipA.ID)
	if status != http.StatusOK || report.Reports != 3 || !report.Removed {
		t.Fatalf("carol report (third): %d %+v %s", status, report, text)
	}
	if n := clipRowCountInDB(t, st, clipA.ID); n != 0 {
		t.Errorf("clip row survived the third report: %d rows", n)
	}
	if n := clipReportCountInDB(t, st, clipA.ID); n != 0 {
		t.Errorf("report rows survived clip removal: %d rows", n)
	}
	if status, _, _ := clipReportAPI(t, base, alice.Token, clipA.ID); status != http.StatusNotFound {
		t.Errorf("reporting a removed clip: %d, want 404", status)
	}
	if status, _, _ := clipReportAPI(t, base, bob.Token, 99999); status != http.StatusNotFound {
		t.Errorf("reporting a missing clip: %d, want 404", status)
	}
	if resp, text := clipRequest(t, http.MethodPost, base+"/api/clips/notanid/report", "", nil); resp.StatusCode != http.StatusNotFound {
		t.Errorf("reporting an invalid id: %d %s", resp.StatusCode, text)
	}
	if got := clipList(t, base, alice.Token, ""); got.Uploaded != 0 || len(got.Clips) != 2 {
		t.Errorf("after auto-delete: uploaded %d clips %d, want 0 and 2", got.Uploaded, len(got.Clips))
	}
	if resp, _ := clipRequest(t, http.MethodGet, fmt.Sprintf("%s/api/clips/%d/demo", base, clipA.ID), "", nil); resp.StatusCode != http.StatusNotFound {
		t.Errorf("demo of a removed clip: %d, want 404", resp.StatusCode)
	}

	// --- DELETE /api/clips/{id}: bearer owner only ---
	if resp, text := clipRequest(t, http.MethodDelete, fmt.Sprintf("%s/api/clips/%d", base, clipB.ID), "", nil); resp.StatusCode != http.StatusUnauthorized {
		t.Errorf("delete without bearer: %d %s", resp.StatusCode, text)
	}
	if resp, text := clipRequest(t, http.MethodDelete, fmt.Sprintf("%s/api/clips/%d", base, clipB.ID), "bad-token", nil); resp.StatusCode != http.StatusUnauthorized {
		t.Errorf("delete with bad bearer: %d %s", resp.StatusCode, text)
	}
	if resp, text := clipRequest(t, http.MethodDelete, fmt.Sprintf("%s/api/clips/%d", base, clipB.ID), alice.Token, nil); resp.StatusCode != http.StatusForbidden {
		t.Errorf("non-owner delete: %d %s", resp.StatusCode, text)
	}
	if n := clipRowCountInDB(t, st, clipB.ID); n != 1 {
		t.Errorf("non-owner delete removed the clip: %d rows", n)
	}
	resp, text := clipRequest(t, http.MethodDelete, fmt.Sprintf("%s/api/clips/%d", base, clipB.ID), bob.Token, nil)
	if resp.StatusCode != http.StatusNoContent {
		t.Fatalf("owner delete: status %d: %s", resp.StatusCode, text)
	}
	if text != "" {
		t.Errorf("204 delete returned a body: %q", text)
	}
	if n := clipRowCountInDB(t, st, clipB.ID); n != 0 {
		t.Errorf("clip row survived owner delete: %d", n)
	}
	if resp, text := clipRequest(t, http.MethodDelete, fmt.Sprintf("%s/api/clips/%d", base, clipB.ID), bob.Token, nil); resp.StatusCode != http.StatusNotFound {
		t.Errorf("delete already-deleted clip: %d %s", resp.StatusCode, text)
	}
	if resp, text := clipRequest(t, http.MethodDelete, base+"/api/clips/99999", alice.Token, nil); resp.StatusCode != http.StatusNotFound {
		t.Errorf("delete missing clip: %d %s", resp.StatusCode, text)
	}
	if resp, text := clipRequest(t, http.MethodDelete, base+"/api/clips/notanid", alice.Token, nil); resp.StatusCode != http.StatusNotFound {
		t.Errorf("delete invalid id: %d %s", resp.StatusCode, text)
	}
	if resp, _ := clipRequest(t, http.MethodGet, fmt.Sprintf("%s/api/clips/%d/demo", base, clipB.ID), "", nil); resp.StatusCode != http.StatusNotFound {
		t.Errorf("demo of a deleted clip: %d, want 404", resp.StatusCode)
	}

	// Auto-delete (alice's clip) and owner delete (bob's clip) free their slots: each can
	// upload one replacement, and the next upload is rejected at the limit again.
	clipD := clipUploadOK(t, base, alice.Token, "Fourth", "ctf_Mint", 10, []byte("demo D"), nil)
	clipE := clipUploadOK(t, base, bob.Token, "Fifth", "ctf_Mint", 10, []byte("demo E"), nil)
	if resp, text := clipRequest(t, http.MethodPost, base+"/api/clips", alice.Token, clipJSONPayload(t, "Sixth", "", 10, []byte("demo"), nil)); resp.StatusCode != http.StatusConflict {
		t.Errorf("upload after refilling to 1: %d %s", resp.StatusCode, text)
	}
	if resp, text := clipRequest(t, http.MethodPost, base+"/api/clips", bob.Token, clipJSONPayload(t, "Sixth bob", "", 10, []byte("demo"), nil)); resp.StatusCode != http.StatusConflict {
		t.Errorf("bob upload after refilling to 1: %d %s", resp.StatusCode, text)
	}
	finalList := clipList(t, base, alice.Token, "")
	if finalList.Uploaded != 1 || len(finalList.Clips) != 3 {
		t.Errorf("final list: uploaded %d clips %d, want 1 and 3", finalList.Uploaded, len(finalList.Clips))
	}
	for _, removedID := range []int64{clipA.ID, clipB.ID} {
		for _, c := range finalList.Clips {
			if c.ID == removedID {
				t.Errorf("removed clip %d is still listed", removedID)
			}
		}
	}
	// The featured clip is deterministic and only ever comes from the clips still present.
	featured := clipList(t, base, "", "").Featured
	if featured == nil {
		t.Fatal("featured clip is null with clips present")
	}
	allowed := map[int64]bool{clipC.ID: true, clipD.ID: true, clipE.ID: true}
	if !allowed[featured.ID] {
		t.Errorf("featured clip %d is not one of the remaining clips %v", featured.ID, allowed)
	}
	if again := clipFeatured(t, base, ""); again.Clip == nil || again.Clip.ID != featured.ID {
		t.Errorf("featured is not stable after deletes: %+v vs %+v", featured, again.Clip)
	}
}

// ---------------------------------------------------------------------------------
// Website forms: report with CSRF (guest and signed in), owner delete, redirects

func TestClipsPageFormsReportAndDelete(t *testing.T) {
	ts, _, st := newTestServer(t)
	base := ts.URL
	_, aliceAuth := webRegister(t, ts, "Alice")
	bobClient, _ := webRegister(t, ts, "Bob")
	carolClient, carolAuth := webRegister(t, ts, "Carol")
	guest := newWebClient(t)

	// One clip per account (the limit): alice's clip gets reported and removed, carol's
	// clip is deleted by its owner, and bob owns neither.
	clipA := clipUploadOK(t, base, aliceAuth.Token, "Form report clip", "ctf_Mint", 12, []byte("demo A"), []byte("RIFF0000WAVEfmt "))
	clipB := clipUploadOK(t, base, carolAuth.Token, "Delete me", "ctf_Mint", 8, []byte("demo B"), nil)

	reportURL := fmt.Sprintf("%s/clips/%d/report", base, clipA.ID)
	deleteURL := fmt.Sprintf("%s/clips/%d/delete", base, clipB.ID)

	// --- Guest reports with the form and CSRF ---
	if resp := get(t, guest, base+"/clips"); resp.StatusCode != http.StatusOK {
		t.Fatalf("guest GET /clips: %d", resp.StatusCode)
	}
	guestCSRF := csrfFor(t, guest, base)
	resp, _ := postForm(t, guest, reportURL, url.Values{"csrf": {guestCSRF}})
	if resp.StatusCode != http.StatusSeeOther {
		t.Fatalf("guest report form: status %d, want 303", resp.StatusCode)
	}
	if loc := resp.Header.Get("Location"); !strings.HasPrefix(loc, "/clips") {
		t.Errorf("guest report redirect = %q, want /clips", loc)
	}
	afterReport := followGet(t, guest, base, resp)
	if !strings.Contains(afterReport, "Thanks for reporting") {
		t.Error("guest report notice missing after redirect")
	}
	if !strings.Contains(afterReport, "Reported — thanks") {
		t.Error("guest page does not show the reported state")
	}
	if strings.Contains(afterReport, fmt.Sprintf(`action="/clips/%d/report"`, clipA.ID)) {
		t.Error("reported clip still shows a report form")
	}
	if n := clipReportCountInDB(t, st, clipA.ID); n != 1 {
		t.Fatalf("guest report rows = %d, want 1", n)
	}
	// A duplicate guest report changes nothing.
	if resp, _ := postForm(t, guest, reportURL, url.Values{"csrf": {guestCSRF}}); resp.StatusCode != http.StatusSeeOther {
		t.Errorf("duplicate guest report: status %d", resp.StatusCode)
	}
	if n := clipReportCountInDB(t, st, clipA.ID); n != 1 {
		t.Errorf("duplicate guest report rows = %d, want 1", n)
	}

	// --- CSRF is required: a signed-in report with a bad token is rejected and not counted ---
	if resp := get(t, bobClient, base+"/clips"); resp.StatusCode != http.StatusOK {
		t.Fatalf("bob GET /clips: %d", resp.StatusCode)
	}
	if resp, _ := postForm(t, bobClient, reportURL, url.Values{"csrf": {"not-the-csrf-token"}}); resp.StatusCode != http.StatusBadRequest {
		t.Errorf("report with bad CSRF: status %d, want 400", resp.StatusCode)
	}
	if resp, _ := postForm(t, bobClient, reportURL, url.Values{}); resp.StatusCode != http.StatusBadRequest {
		t.Errorf("report with no CSRF: status %d, want 400", resp.StatusCode)
	}
	if n := clipReportCountInDB(t, st, clipA.ID); n != 1 {
		t.Errorf("bad-CSRF reports were counted: %d rows, want 1", n)
	}

	// Bob reports through the form with his valid CSRF token.
	bobCSRF := csrfFor(t, bobClient, base)
	resp, _ = postForm(t, bobClient, reportURL, url.Values{"csrf": {bobCSRF}})
	if resp.StatusCode != http.StatusSeeOther {
		t.Fatalf("bob report form: status %d", resp.StatusCode)
	}
	followGet(t, bobClient, base, resp)
	if n := clipReportCountInDB(t, st, clipA.ID); n != 2 {
		t.Fatalf("report rows after bob = %d, want 2", n)
	}
	resp = get(t, bobClient, base+"/clips")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("bob GET /clips after report: %d", resp.StatusCode)
	}
	bobPage := body(t, resp)
	if !strings.Contains(bobPage, "Reported — thanks") {
		t.Error("bob does not see the reported state")
	}
	if strings.Contains(bobPage, fmt.Sprintf(`action="/clips/%d/delete"`, clipA.ID)) || strings.Contains(bobPage, fmt.Sprintf(`action="/clips/%d/delete"`, clipB.ID)) {
		t.Error("non-owner bob sees delete forms on /clips")
	}

	// --- The third reporter (carol) removes the clip and gets the removal notice ---
	if resp := get(t, carolClient, base+"/clips"); resp.StatusCode != http.StatusOK {
		t.Fatalf("carol GET /clips: %d", resp.StatusCode)
	}
	carolCSRF := csrfFor(t, carolClient, base)
	resp, _ = postForm(t, carolClient, reportURL, url.Values{"csrf": {carolCSRF}})
	if resp.StatusCode != http.StatusSeeOther {
		t.Fatalf("carol report form: status %d", resp.StatusCode)
	}
	carolAfter := followGet(t, carolClient, base, resp)
	if !strings.Contains(carolAfter, "removed after reaching three reports") {
		t.Error("third reporter did not get the removal notice")
	}
	if strings.Contains(carolAfter, "Form report clip") {
		t.Error("removed clip is still shown on /clips")
	}
	if n := clipRowCountInDB(t, st, clipA.ID); n != 0 {
		t.Errorf("clip row after third form report: %d", n)
	}
	if n := clipReportCountInDB(t, st, clipA.ID); n != 0 {
		t.Errorf("report rows after form removal: %d", n)
	}

	// --- Delete form: guests are sent to sign in ---
	guestDelete := fmt.Sprintf("%s/clips/%d/delete", base, clipB.ID)
	resp, _ = postForm(t, guest, guestDelete, url.Values{"csrf": {guestCSRF}})
	if resp.StatusCode != http.StatusSeeOther {
		t.Fatalf("guest delete form: status %d, want 303", resp.StatusCode)
	}
	if loc := resp.Header.Get("Location"); !strings.HasPrefix(loc, "/login?next=") || !strings.Contains(loc, "%2Fclips") {
		t.Errorf("guest delete redirect = %q, want login with next=/clips", loc)
	}
	if n := clipRowCountInDB(t, st, clipB.ID); n != 1 {
		t.Errorf("guest delete removed the clip: %d rows", n)
	}

	// --- Delete form: a signed-in non-owner is refused ---
	resp, _ = postForm(t, bobClient, deleteURL, url.Values{"csrf": {bobCSRF}})
	if resp.StatusCode != http.StatusSeeOther {
		t.Fatalf("non-owner delete form: status %d", resp.StatusCode)
	}
	if loc := resp.Header.Get("Location"); !strings.HasPrefix(loc, "/clips") {
		t.Errorf("non-owner delete redirect = %q", loc)
	}
	nonOwnerPage := followGet(t, bobClient, base, resp)
	if !strings.Contains(nonOwnerPage, "You can only delete your own clips.") {
		t.Error("non-owner delete error message missing")
	}
	if n := clipRowCountInDB(t, st, clipB.ID); n != 1 {
		t.Errorf("non-owner delete removed the clip: %d rows", n)
	}

	// --- Delete form: bad CSRF is rejected for the owner ---
	if resp := get(t, carolClient, base+"/clips"); resp.StatusCode != http.StatusOK {
		t.Fatalf("carol GET /clips: %d", resp.StatusCode)
	}
	if resp, _ := postForm(t, carolClient, deleteURL, url.Values{"csrf": {"wrong-token"}}); resp.StatusCode != http.StatusBadRequest {
		t.Errorf("owner delete with bad CSRF: status %d, want 400", resp.StatusCode)
	}
	if n := clipRowCountInDB(t, st, clipB.ID); n != 1 {
		t.Errorf("bad-CSRF delete removed the clip: %d rows", n)
	}

	// --- Delete form: the owner deletes and is redirected to /clips ---
	carolPage := body(t, get(t, carolClient, base+"/clips"))
	if !strings.Contains(carolPage, fmt.Sprintf(`action="/clips/%d/delete"`, clipB.ID)) {
		t.Error("owner /clips page is missing the delete form")
	}
	resp, _ = postForm(t, carolClient, deleteURL, url.Values{"csrf": {carolCSRF}})
	if resp.StatusCode != http.StatusSeeOther {
		t.Fatalf("owner delete form: status %d, want 303", resp.StatusCode)
	}
	if loc := resp.Header.Get("Location"); !strings.HasPrefix(loc, "/clips") {
		t.Errorf("owner delete redirect = %q, want /clips", loc)
	}
	afterDelete := followGet(t, carolClient, base, resp)
	if !strings.Contains(afterDelete, "Clip deleted.") {
		t.Error("owner delete notice missing after redirect")
	}
	if strings.Contains(afterDelete, "Delete me") {
		t.Error("deleted clip is still shown on /clips")
	}
	if n := clipRowCountInDB(t, st, clipB.ID); n != 0 {
		t.Errorf("clip row after owner delete form: %d", n)
	}

	// --- Missing or invalid clip ids redirect back with an error ---
	for _, tc := range []struct {
		name   string
		client *http.Client
		target string
		csrf   string
		want   string
	}{
		{"report missing", guest, base + "/clips/99999/report", guestCSRF, "no longer exists"},
		{"delete missing", carolClient, base + "/clips/99999/delete", carolCSRF, "no longer exists"},
		{"report invalid", guest, base + "/clips/notanid/report", guestCSRF, "no longer exists"},
		{"delete invalid", carolClient, base + "/clips/notanid/delete", carolCSRF, "no longer exists"},
	} {
		resp, _ := postForm(t, tc.client, tc.target, url.Values{"csrf": {tc.csrf}})
		if resp.StatusCode != http.StatusSeeOther {
			t.Errorf("%s: status %d, want 303", tc.name, resp.StatusCode)
			continue
		}
		page := followGet(t, tc.client, base, resp)
		if !strings.Contains(page, tc.want) {
			t.Errorf("%s: redirect page is missing %q", tc.name, tc.want)
		}
	}
}

// ---------------------------------------------------------------------------------
// Page links and HTML escaping of user content

func TestNewsAndClipsNavAndEscaping(t *testing.T) {
	ts, _, _ := newTestServer(t)
	base := ts.URL
	guest := newWebClient(t)

	// News and Clips are in the header navigation and the footer of public pages.
	home := body(t, get(t, guest, base+"/"))
	for _, link := range []string{`href="/news"`, `href="/clips"`} {
		if got := strings.Count(home, link); got != 2 {
			t.Errorf("home page has %d %s links, want header and footer", got, link)
		}
	}

	// Empty /clips page: a helpful empty state and no forms.
	resp := get(t, guest, base+"/clips")
	empty := body(t, resp)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /clips empty: %d", resp.StatusCode)
	}
	for _, want := range []string{
		`<a href="/clips" aria-current="page">Clips</a>`,
		"No clips yet",
		"No clip of the week yet",
		"Download the game",
		`href="/downloads"`,
		"Sign in",
	} {
		if !strings.Contains(empty, want) {
			t.Errorf("empty /clips missing %q", want)
		}
	}
	if strings.Contains(empty, "/delete") || strings.Contains(empty, "/report") {
		t.Error("empty /clips shows report or delete forms")
	}

	// A clip whose title and map contain markup must be escaped on both pages, while the
	// API returns the exact text to the client (JSON decoding restores it).
	alice := registerAccount(t, ts, "Alice", "correct horse battery")
	title := `"><script>alert(1)</script>`
	mapName := `<b>Mint</b>`
	clip := clipUploadOK(t, base, alice.Token, title, mapName, 10, []byte("demo"), nil)

	apiClips := clipList(t, base, "", "")
	if len(apiClips.Clips) != 1 || apiClips.Clips[0].ID != clip.ID || apiClips.Clips[0].Title != title || apiClips.Clips[0].Map != mapName {
		t.Errorf("API clip text = %+v, want title %q map %q", apiClips.Clips, title, mapName)
	}

	for _, path := range []string{"/clips", "/news"} {
		resp := get(t, guest, base+path)
		page := body(t, resp)
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("GET %s: %d", path, resp.StatusCode)
		}
		if strings.Contains(page, "<script>alert(1)</script>") {
			t.Errorf("%s contains unescaped clip title markup", path)
		}
		if strings.Contains(page, "<script>alert") {
			t.Errorf("%s contains an injected script tag", path)
		}
		if !strings.Contains(page, "&lt;script&gt;alert(1)&lt;/script&gt;") {
			t.Errorf("%s does not show the escaped clip title", path)
		}
		if !strings.Contains(page, "&lt;b&gt;Mint&lt;/b&gt;") {
			t.Errorf("%s does not show the escaped map name", path)
		}
		if !strings.Contains(page, `href="/player/Alice"`) {
			t.Errorf("%s missing the author profile link", path)
		}
		if strings.Contains(page, "{{") || strings.Contains(page, "%!") {
			t.Errorf("%s template output looks unfinished", path)
		}
	}

	// With a single clip the page counts it in the singular and states the one-clip limit.
	clipsOnly := body(t, get(t, guest, base+"/clips"))
	for _, want := range []string{
		"1 clip from the community, newest first.",
		"Each player can have up to 1 clip at a time.",
		"up to 1 clip",
	} {
		if !strings.Contains(clipsOnly, want) {
			t.Errorf("/clips with one clip missing %q", want)
		}
	}
	if strings.Contains(clipsOnly, "up to 3 clips") {
		t.Error("/clips still states the old three-clip limit")
	}
}

// ---------------------------------------------------------------------------------
// Clip video: transcode through a stub, MP4 endpoint with Range, fallbacks

func TestClipVideoUploadTranscodeAndRange(t *testing.T) {
	ts, _, st := newTestServer(t)
	base := ts.URL
	alice := registerAccount(t, ts, "Alice", "correct horse battery")
	bob := registerAccount(t, ts, "Bob", "correct horse battery")
	carol := registerAccount(t, ts, "Carol", "correct horse battery")
	dave := registerAccount(t, ts, "Dave", "correct horse battery")
	erin := registerAccount(t, ts, "Erin", "correct horse battery")

	original := clipVideoTranscoder
	defer func() { clipVideoTranscoder = original }()

	fakeMP4 := []byte("\x00\x00\x00\x18ftypmp42\x00\x00\x00\x00mp42isomfake mp4 bytes for the web player")
	type transcodeCall struct {
		ffmpegPath       string
		avi, voice, game []byte
		startMS          int
	}
	var calls []transcodeCall
	clipVideoTranscoder = func(ctx context.Context, ffmpegPath string, avi, voice, game []byte, startMS int) ([]byte, error) {
		calls = append(calls, transcodeCall{
			ffmpegPath: ffmpegPath,
			avi:        append([]byte(nil), avi...),
			voice:      append([]byte(nil), voice...),
			game:       append([]byte(nil), game...),
			startMS:    startMS,
		})
		return append([]byte(nil), fakeMP4...), nil
	}

	demo := []byte("SRDM-video-demo")
	wav := []byte("RIFF\x24\x00\x00\x00WAVEfmt data")
	game := []byte("RIFF\x24\x00\x00\x00WAVEfmt game-audio-data")
	avi := clipTestAVI("frame-one", "frame-two")

	// --- 1) video + voice + game audio + video_start_ms: the stub gets all of them and the MP4 is stored ---
	resp, text := clipRequest(t, http.MethodPost, base+"/api/clips", alice.Token,
		clipVideoJSONPayloadWithGame(t, "Video clip", "ctf_Mint", 45, demo, wav, game, avi, 4500))
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("upload video clip: status %d: %s", resp.StatusCode, text)
	}
	var envelope map[string]json.RawMessage
	if err := json.Unmarshal([]byte(text), &envelope); err != nil {
		t.Fatalf("decode upload envelope: %v: %s", err, text)
	}
	assertClipJSONKeys(t, envelope["clip"], "upload video clip")
	var upload clipUploadResponse
	if err := json.Unmarshal([]byte(text), &upload); err != nil {
		t.Fatalf("decode upload: %v: %s", err, text)
	}
	clip1 := upload.Clip
	if !clip1.HasVideo || clip1.VideoSize != len(fakeMP4) || !clip1.HasVoice || clip1.VoiceSize != len(wav) || clip1.DemoSize != len(demo) ||
		!clip1.HasSource || clip1.SourceSize != len(avi) || !clip1.HasGameAudio || clip1.GameAudioSize != len(game) {
		t.Fatalf("uploaded video clip sizes/flags = %+v", clip1)
	}
	if !clip1.Mine || clip1.Reported {
		t.Fatalf("uploaded video clip viewer flags = %+v", clip1)
	}
	if len(calls) != 1 {
		t.Fatalf("transcoder calls after first upload = %d, want 1", len(calls))
	}
	if calls[0].ffmpegPath != "ffmpeg" {
		t.Errorf("transcoder ffmpeg path = %q, want the default %q", calls[0].ffmpegPath, "ffmpeg")
	}
	if !bytes.Equal(calls[0].avi, avi) || !bytes.Equal(calls[0].voice, wav) || !bytes.Equal(calls[0].game, game) || calls[0].startMS != 4500 {
		t.Errorf("transcoder input = path %q avi %d bytes voice %d bytes game %d bytes start %d", calls[0].ffmpegPath, len(calls[0].avi), len(calls[0].voice), len(calls[0].game), calls[0].startMS)
	}
	if got := clipVideoLengthInDB(t, st, clip1.ID); got != len(fakeMP4) {
		t.Errorf("stored video column length = %d, want %d (the transcoded MP4, not the AVI)", got, len(fakeMP4))
	}
	if got := clipSourceLengthInDB(t, st, clip1.ID); got != len(avi) {
		t.Errorf("stored source column length = %d, want %d (the original MJPEG AVI)", got, len(avi))
	}
	if got := clipGameAudioLengthInDB(t, st, clip1.ID); got != len(game) {
		t.Errorf("stored game_audio column length = %d, want %d (the uploaded game WAV)", got, len(game))
	}

	// --- GET /api/clips/{id}/video: inline MP4 with Range support ---
	videoURL := fmt.Sprintf("%s/api/clips/%d/video", base, clip1.ID)
	resp, raw := clipVideoRequest(t, http.MethodGet, videoURL, nil)
	if resp.StatusCode != http.StatusOK || !bytes.Equal(raw, fakeMP4) {
		t.Fatalf("video GET: status %d, %d bytes", resp.StatusCode, len(raw))
	}
	if ct := resp.Header.Get("Content-Type"); ct != "video/mp4" {
		t.Errorf("video Content-Type = %q, want video/mp4", ct)
	}
	if cd := resp.Header.Get("Content-Disposition"); cd != fmt.Sprintf(`inline; filename="clip-%d.mp4"`, clip1.ID) {
		t.Errorf("video Content-Disposition = %q", cd)
	}
	if ar := resp.Header.Get("Accept-Ranges"); ar != "bytes" {
		t.Errorf("video Accept-Ranges = %q, want bytes", ar)
	}
	if cl := resp.Header.Get("Content-Length"); cl != strconv.Itoa(len(fakeMP4)) {
		t.Errorf("video Content-Length = %q, want %d", cl, len(fakeMP4))
	}

	// First four bytes: 206 with Content-Range, the requested slice and video/mp4.
	resp, raw = clipVideoRequest(t, http.MethodGet, videoURL, map[string]string{"Range": "bytes=0-3"})
	if resp.StatusCode != http.StatusPartialContent || !bytes.Equal(raw, fakeMP4[:4]) {
		t.Errorf("Range 0-3: status %d body %q", resp.StatusCode, raw)
	}
	if cr := resp.Header.Get("Content-Range"); cr != fmt.Sprintf("bytes 0-3/%d", len(fakeMP4)) {
		t.Errorf("Range 0-3 Content-Range = %q", cr)
	}
	if ct := resp.Header.Get("Content-Type"); ct != "video/mp4" {
		t.Errorf("Range 0-3 Content-Type = %q", ct)
	}
	if cl := resp.Header.Get("Content-Length"); cl != "4" {
		t.Errorf("Range 0-3 Content-Length = %q, want 4", cl)
	}
	// Open-ended range to the end (the player seeking forward).
	resp, raw = clipVideoRequest(t, http.MethodGet, videoURL, map[string]string{"Range": "bytes=4-"})
	if resp.StatusCode != http.StatusPartialContent || !bytes.Equal(raw, fakeMP4[4:]) {
		t.Errorf("Range 4-: status %d body %q", resp.StatusCode, raw)
	}
	if cr := resp.Header.Get("Content-Range"); cr != fmt.Sprintf("bytes 4-%d/%d", len(fakeMP4)-1, len(fakeMP4)) {
		t.Errorf("Range 4- Content-Range = %q", cr)
	}
	// Suffix range: the last five bytes.
	resp, raw = clipVideoRequest(t, http.MethodGet, videoURL, map[string]string{"Range": "bytes=-5"})
	if resp.StatusCode != http.StatusPartialContent || !bytes.Equal(raw, fakeMP4[len(fakeMP4)-5:]) {
		t.Errorf("Range -5: status %d body %q", resp.StatusCode, raw)
	}
	// An unsatisfiable range is 416, not a broken 200.
	resp, _ = clipVideoRequest(t, http.MethodGet, videoURL, map[string]string{"Range": "bytes=999999-"})
	if resp.StatusCode != http.StatusRequestedRangeNotSatisfiable {
		t.Errorf("unsatisfiable Range: status %d, want 416", resp.StatusCode)
	}
	// HEAD advertises the size without a body.
	resp, raw = clipVideoRequest(t, http.MethodHead, videoURL, nil)
	if resp.StatusCode != http.StatusOK || len(raw) != 0 || resp.Header.Get("Content-Length") != strconv.Itoa(len(fakeMP4)) {
		t.Errorf("HEAD video: status %d body %d Content-Length %q", resp.StatusCode, len(raw), resp.Header.Get("Content-Length"))
	}
	// Demo and voice are unchanged by the video.
	if resp, got := clipRequest(t, http.MethodGet, fmt.Sprintf("%s/api/clips/%d/demo", base, clip1.ID), "", nil); resp.StatusCode != http.StatusOK || got != string(demo) {
		t.Errorf("demo beside video: status %d bytes %q", resp.StatusCode, got)
	}
	if resp, got := clipRequest(t, http.MethodGet, fmt.Sprintf("%s/api/clips/%d/voice", base, clip1.ID), "", nil); resp.StatusCode != http.StatusOK || got != string(wav) {
		t.Errorf("voice beside video: status %d bytes %q", resp.StatusCode, got)
	}

	// --- 2) video without voice, with a start offset ---
	resp, text = clipRequest(t, http.MethodPost, base+"/api/clips", bob.Token,
		clipVideoJSONPayload(t, "Video no voice", "ctf_Rotten", 60, demo, nil, avi, 30000))
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("upload silent video: status %d: %s", resp.StatusCode, text)
	}
	var upload2 clipUploadResponse
	if err := json.Unmarshal([]byte(text), &upload2); err != nil {
		t.Fatal(err)
	}
	clip2 := upload2.Clip
	if !clip2.HasVideo || clip2.VideoSize != len(fakeMP4) || clip2.HasVoice || clip2.VoiceSize != 0 ||
		!clip2.HasSource || clip2.SourceSize != len(avi) || clip2.HasGameAudio || clip2.GameAudioSize != 0 {
		t.Errorf("silent video clip = %+v", clip2)
	}
	if got := clipGameAudioLengthInDB(t, st, clip2.ID); got != 0 {
		t.Errorf("silent video clip stored %d game audio bytes, want none", got)
	}
	if len(calls) != 2 || len(calls[1].voice) != 0 || calls[1].startMS != 30000 {
		t.Errorf("transcoder call for silent video = %+v (calls %d)", calls, len(calls))
	}
	if resp, text := clipRequest(t, http.MethodGet, fmt.Sprintf("%s/api/clips/%d/video", base, clip2.ID), "", nil); resp.StatusCode != http.StatusOK {
		t.Errorf("video without voice: status %d %s", resp.StatusCode, text)
	}
	if resp, text := clipRequest(t, http.MethodGet, fmt.Sprintf("%s/api/clips/%d/voice", base, clip2.ID), "", nil); resp.StatusCode != http.StatusNotFound {
		t.Errorf("voice of silent video clip: status %d %s", resp.StatusCode, text)
	}
	if resp, text := clipRequest(t, http.MethodGet, fmt.Sprintf("%s/api/clips/%d/game", base, clip2.ID), "", nil); resp.StatusCode != http.StatusNotFound {
		t.Errorf("game audio of silent video clip: status %d %s", resp.StatusCode, text)
	}
	if resp, raw := clipVideoRequest(t, http.MethodGet, fmt.Sprintf("%s/api/clips/%d/source", base, clip2.ID), nil); resp.StatusCode != http.StatusOK || !bytes.Equal(raw, avi) {
		t.Errorf("source of video without voice: status %d, %d bytes", resp.StatusCode, len(raw))
	}

	// --- 3) video_start_ms omitted: the decoder defaults it to 0 ---
	omitted, err := json.Marshal(map[string]any{
		"title":            "Omitted start",
		"map":              "",
		"duration_seconds": 10,
		"demo_base64":      base64.StdEncoding.EncodeToString(demo),
		"video_base64":     base64.StdEncoding.EncodeToString(avi),
	})
	if err != nil {
		t.Fatal(err)
	}
	resp, text = clipRequest(t, http.MethodPost, base+"/api/clips", carol.Token, omitted)
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("upload video with omitted video_start_ms: status %d: %s", resp.StatusCode, text)
	}
	var upload3 clipUploadResponse
	if err := json.Unmarshal([]byte(text), &upload3); err != nil {
		t.Fatal(err)
	}
	clip3 := upload3.Clip
	if !clip3.HasVideo || len(calls) != 3 || calls[2].startMS != 0 ||
		!clip3.HasSource || clip3.SourceSize != len(avi) || clip3.HasGameAudio || clip3.GameAudioSize != 0 {
		t.Errorf("omitted start: %+v, calls %d, start %d", clip3, len(calls), calls[len(calls)-1].startMS)
	}

	// Alice's second upload is rejected by the clip limit before the body is transcoded.
	resp, text = clipRequest(t, http.MethodPost, base+"/api/clips", alice.Token,
		clipVideoJSONPayload(t, "Second video", "", 10, demo, nil, avi, 0))
	if resp.StatusCode != http.StatusConflict {
		t.Errorf("second upload with video: status %d, want 409: %s", resp.StatusCode, text)
	}
	if len(calls) != 3 {
		t.Errorf("transcoder ran for a rejected second upload: %d calls", len(calls))
	}

	// --- 4) boundary video_start_ms=120000 is accepted, and erin can upload without video ---
	resp, text = clipRequest(t, http.MethodPost, base+"/api/clips", dave.Token,
		clipVideoJSONPayload(t, "Max start", "ctf_Mint", 120, demo, nil, avi, 120000))
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("upload with video_start_ms=120000: status %d: %s", resp.StatusCode, text)
	}
	var upload4 clipUploadResponse
	if err := json.Unmarshal([]byte(text), &upload4); err != nil {
		t.Fatal(err)
	}
	clip4 := upload4.Clip
	if !clip4.HasVideo || len(calls) != 4 || calls[3].startMS != 120000 ||
		!clip4.HasSource || clip4.SourceSize != len(avi) || clip4.HasGameAudio || clip4.GameAudioSize != 0 {
		t.Errorf("max start clip = %+v, calls %d", clip4, len(calls))
	}
	clip5 := clipUploadOK(t, base, erin.Token, "Old clip", "ctf_Mint", 10, []byte("old demo"), nil)
	if clip5.HasVideo || clip5.VideoSize != 0 || clip5.HasSource || clip5.SourceSize != 0 || clip5.HasGameAudio || clip5.GameAudioSize != 0 {
		t.Errorf("old clip reports video: %+v", clip5)
	}
	if len(calls) != 4 {
		t.Errorf("transcoder ran for a clip uploaded without video: %d calls", len(calls))
	}
	for _, suffix := range []string{"video", "source", "game"} {
		if resp, text := clipRequest(t, http.MethodGet, fmt.Sprintf("%s/api/clips/%d/%s", base, clip5.ID, suffix), "", nil); resp.StatusCode != http.StatusNotFound {
			t.Errorf("%s of a clip without video: status %d %s", suffix, resp.StatusCode, text)
		}
	}
	for _, target := range []string{
		base + "/api/clips/99999/video", base + "/api/clips/abc/video",
		base + "/api/clips/99999/source", base + "/api/clips/abc/source",
		base + "/api/clips/99999/game", base + "/api/clips/abc/game",
	} {
		if resp, text := clipRequest(t, http.MethodGet, target, "", nil); resp.StatusCode != http.StatusNotFound {
			t.Errorf("GET %s: status %d %s", target, resp.StatusCode, text)
		}
	}

	// --- Listing carries has_video/video_size and the source/game-audio flags and sizes ---
	list := clipList(t, base, bob.Token, "")
	if len(list.Clips) != 5 {
		t.Fatalf("list clips = %d, want 5", len(list.Clips))
	}
	for _, c := range list.Clips {
		switch c.ID {
		case clip1.ID:
			if !c.HasVideo || c.VideoSize != len(fakeMP4) || !c.HasSource || c.SourceSize != len(avi) ||
				!c.HasGameAudio || c.GameAudioSize != len(game) {
				t.Errorf("listed full clip %d: %+v", c.ID, c)
			}
		case clip2.ID, clip3.ID, clip4.ID:
			if !c.HasVideo || c.VideoSize != len(fakeMP4) || !c.HasSource || c.SourceSize != len(avi) ||
				c.HasGameAudio || c.GameAudioSize != 0 {
				t.Errorf("listed video-only clip %d: %+v", c.ID, c)
			}
		case clip5.ID:
			if c.HasVideo || c.VideoSize != 0 || c.HasSource || c.SourceSize != 0 || c.HasGameAudio || c.GameAudioSize != 0 {
				t.Errorf("listed clip without video: %+v", c)
			}
		default:
			t.Errorf("unexpected clip id %d in list", c.ID)
		}
	}

	// --- The /clips page and the shared featured card show the player ---
	guest := newWebClient(t)
	clipsHTML := body(t, get(t, guest, base+"/clips"))
	for _, id := range []int64{clip1.ID, clip2.ID, clip3.ID, clip4.ID} {
		wantVideo := fmt.Sprintf(`<video controls preload="metadata" playsinline src="/api/clips/%d/video"></video>`, id)
		if !strings.Contains(clipsHTML, wantVideo) {
			t.Errorf("/clips missing video player for clip %d", id)
		}
		wantDownload := fmt.Sprintf(`href="/api/clips/%d/video">Download video (MP4)</a>`, id)
		if !strings.Contains(clipsHTML, wantDownload) {
			t.Errorf("/clips missing Download video (MP4) link for clip %d", id)
		}
	}
	if !strings.Contains(clipsHTML, `<div class="clip-video">`) {
		t.Error("/clips video player is missing the .clip-video wrapper")
	}
	if strings.Contains(clipsHTML, fmt.Sprintf(`src="/api/clips/%d/video"`, clip5.ID)) {
		t.Error("/clips renders a video player for a clip without video")
	}
	if !strings.Contains(clipsHTML, "video unavailable — download the demo") {
		t.Error("/clips is missing the video-unavailable note for clips without video")
	}
	if !strings.Contains(clipsHTML, "Download demo") || !strings.Contains(clipsHTML, "Report") {
		t.Error("/clips lost the demo download or report controls")
	}

	// The featured clip is one of this week's five; its card follows has_video.
	featured := clipList(t, base, "", "").Featured
	if featured == nil {
		t.Fatal("no featured clip with clips present")
	}
	newsHTML := body(t, get(t, guest, base+"/news"))
	if featured.HasVideo {
		wantVideo := fmt.Sprintf(`<video controls preload="metadata" playsinline src="/api/clips/%d/video"></video>`, featured.ID)
		if !strings.Contains(newsHTML, wantVideo) {
			t.Errorf("/news featured card missing video player for clip %d", featured.ID)
		}
		if !strings.Contains(newsHTML, fmt.Sprintf(`href="/api/clips/%d/video">Download video (MP4)</a>`, featured.ID)) {
			t.Errorf("/news featured card missing Download video (MP4) link for clip %d", featured.ID)
		}
	} else {
		if !strings.Contains(newsHTML, "video unavailable — download the demo") {
			t.Error("/news featured card missing the video-unavailable note")
		}
	}
}

// New clients encode the MP4 themselves: the platform stores it as the web video and the
// uploaded AVI as the in-game source, never running ffmpeg. Older clients' AVI-only
// uploads still use the transcoder (covered below and in the transcode test).
func TestClipVideoUploadClientMP4(t *testing.T) {
	ts, _, st := newTestServer(t)
	base := ts.URL
	alice := registerAccount(t, ts, "Alice", "correct horse battery")
	bob := registerAccount(t, ts, "Bob", "correct horse battery")
	carol := registerAccount(t, ts, "Carol", "correct horse battery")

	original := clipVideoTranscoder
	defer func() { clipVideoTranscoder = original }()
	calls := 0
	clipVideoTranscoder = func(ctx context.Context, ffmpegPath string, avi, voice, game []byte, startMS int) ([]byte, error) {
		calls++
		return []byte("SHOULD NOT BE CALLED"), nil
	}

	demo := []byte("SRDM-client-mp4-demo")
	wav := []byte("RIFF\x24\x00\x00\x00WAVEfmt voice")
	game := []byte("RIFF\x24\x00\x00\x00WAVEfmt game")
	avi := clipTestAVI("frame-one", "frame-two")
	// An MP4-shaped payload: ftyp at bytes 4..8 is the server's check.
	mp4 := append([]byte("\x00\x00\x00\x18ftypmp42\x00\x00\x00\x00mp42isom"), []byte("client-encoded h264/aac video bytes")...)

	resp, text := clipRequest(t, http.MethodPost, base+"/api/clips", alice.Token,
		clipVideoJSONPayloadWithMP4(t, "Client MP4", "ctf_Mint", 30, demo, wav, game, avi, mp4, 4500))
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("upload client MP4: status %d: %s", resp.StatusCode, text)
	}
	var upload clipUploadResponse
	if err := json.Unmarshal([]byte(text), &upload); err != nil {
		t.Fatalf("decode upload: %v: %s", err, text)
	}
	clip := upload.Clip
	if !clip.HasVideo || clip.VideoSize != len(mp4) || clip.VideoSize == len(avi) ||
		!clip.HasSource || clip.SourceSize != len(avi) ||
		!clip.HasVoice || clip.VoiceSize != len(wav) || clip.DemoSize != len(demo) ||
		!clip.HasGameAudio || clip.GameAudioSize != len(game) {
		t.Fatalf("client MP4 clip = %+v, want the MP4 as video and the AVI as source", clip)
	}
	if calls != 0 {
		t.Errorf("transcoder called %d times for a client-encoded MP4, want 0", calls)
	}
	if got := clipVideoLengthInDB(t, st, clip.ID); got != len(mp4) {
		t.Errorf("stored video column = %d bytes, want the client MP4's %d", got, len(mp4))
	}
	if got := clipSourceLengthInDB(t, st, clip.ID); got != len(avi) {
		t.Errorf("stored source column = %d bytes, want the AVI's %d", got, len(avi))
	}
	// The video endpoint serves the client's MP4 inline with Range support.
	videoURL := fmt.Sprintf("%s/api/clips/%d/video", base, clip.ID)
	resp, raw := clipVideoRequest(t, http.MethodGet, videoURL, nil)
	if resp.StatusCode != http.StatusOK || !bytes.Equal(raw, mp4) || resp.Header.Get("Content-Type") != "video/mp4" {
		t.Errorf("client MP4 GET: status %d, %d bytes, type %q", resp.StatusCode, len(raw), resp.Header.Get("Content-Type"))
	}
	resp, raw = clipVideoRequest(t, http.MethodGet, videoURL, map[string]string{"Range": "bytes=0-3"})
	if resp.StatusCode != http.StatusPartialContent || !bytes.Equal(raw, mp4[:4]) {
		t.Errorf("client MP4 Range 0-3: status %d body %q", resp.StatusCode, raw)
	}

	// An MP4 without an AVI is still a valid web video; the game replays its demo.
	resp, text = clipRequest(t, http.MethodPost, base+"/api/clips", bob.Token,
		clipVideoJSONPayloadWithMP4(t, "MP4 only", "ctf_Rotten", 15, demo, nil, nil, nil, mp4, 0))
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("upload MP4 without AVI: status %d: %s", resp.StatusCode, text)
	}
	var upload2 clipUploadResponse
	if err := json.Unmarshal([]byte(text), &upload2); err != nil {
		t.Fatal(err)
	}
	if !upload2.Clip.HasVideo || upload2.Clip.VideoSize != len(mp4) || upload2.Clip.HasSource || upload2.Clip.SourceSize != 0 {
		t.Errorf("MP4-only clip = %+v, want web video and no in-game source", upload2.Clip)
	}
	if calls != 0 {
		t.Errorf("transcoder called %d times for MP4-only uploads, want 0", calls)
	}

	// Bad MP4 fields are rejected like the AVI's: not MP4-shaped, invalid base64 and
	// over the 28 MiB cap.
	badMP4s := []struct {
		name    string
		payload []byte
		want    string
	}{
		{"not an mp4", clipVideoJSONPayloadWithMP4(t, "Bad MP4", "", 10, demo, nil, nil, avi, []byte("this is not an mp4 file at all"), 0), "mp4_base64"},
		{"invalid mp4 base64", []byte(`{"title":"Bad mp4 b64","map":"","duration_seconds":10,"demo_base64":"` + base64.StdEncoding.EncodeToString(demo) + `","mp4_base64":"***not-base64***"}`), "mp4_base64"},
	}
	for _, tc := range badMP4s {
		resp, text := clipRequest(t, http.MethodPost, base+"/api/clips", carol.Token, tc.payload)
		if resp.StatusCode != http.StatusBadRequest || !strings.Contains(text, tc.want) {
			t.Errorf("%s: status %d: %s (want mention of %q)", tc.name, resp.StatusCode, text, tc.want)
		}
	}
	bigMP4 := make([]byte, maxClipMP4Bytes+1)
	copy(bigMP4[4:8], "ftyp")
	resp, text = clipRequest(t, http.MethodPost, base+"/api/clips", carol.Token,
		clipVideoJSONPayloadWithMP4(t, "Big MP4", "", 10, demo, nil, nil, avi, bigMP4, 0))
	if resp.StatusCode != http.StatusBadRequest || !strings.Contains(text, "mp4_base64 is too large") {
		t.Errorf("oversized MP4: status %d: %s", resp.StatusCode, text)
	}
	if calls != 0 {
		t.Errorf("transcoder called %d times for rejected MP4 uploads, want 0", calls)
	}
	if got := clipList(t, base, alice.Token, ""); got.Uploaded != 1 {
		t.Errorf("rejected MP4 uploads created clips: uploaded %d, want 1", got.Uploaded)
	}
}

func TestClipVideoValidationAndFallback(t *testing.T) {
	ts, srv, st := newTestServer(t)
	base := ts.URL
	alice := registerAccount(t, ts, "Alice", "correct horse battery")
	bob := registerAccount(t, ts, "Bob", "correct horse battery")
	carol := registerAccount(t, ts, "Carol", "correct horse battery")

	original := clipVideoTranscoder
	defer func() { clipVideoTranscoder = original }()

	calls := 0
	clipVideoTranscoder = func(ctx context.Context, ffmpegPath string, avi, voice, game []byte, startMS int) ([]byte, error) {
		calls++
		return []byte("FAKEMP4"), nil
	}

	validDemo := []byte("SRDM-demo")
	avi := clipTestAVI("frames")

	// video_start_ms outside 0..120000 is rejected.
	for _, ms := range []int{-1, 120001} {
		resp, text := clipRequest(t, http.MethodPost, base+"/api/clips", alice.Token,
			clipVideoJSONPayload(t, "Bad start", "", 10, validDemo, nil, avi, ms))
		if resp.StatusCode != http.StatusBadRequest || !strings.Contains(text, "video_start_ms") {
			t.Errorf("video_start_ms=%d: status %d: %s", ms, resp.StatusCode, text)
		}
	}

	// Invalid video payloads are rejected with 400 before anything is transcoded.
	badVideos := []struct {
		name    string
		payload []byte
		want    string
	}{
		{"not an avi", clipVideoJSONPayload(t, "Bad avi", "", 10, validDemo, nil, []byte("this is not an avi file at all"), 0), "AVI"},
		{"wrong form type", clipVideoJSONPayload(t, "Wrong type", "", 10, validDemo, nil, append([]byte("RIFF\x24\x00\x00\x00WAVE"), make([]byte, 32)...), 0), "AVI"},
		{"too short", clipVideoJSONPayload(t, "Short", "", 10, validDemo, nil, []byte("RIFF"), 0), "AVI"},
		{"invalid video base64", []byte(`{"title":"Bad b64","map":"","duration_seconds":10,"demo_base64":"` + base64.StdEncoding.EncodeToString(validDemo) + `","video_base64":"***not-base64***"}`), "video_base64"},
	}
	for _, tc := range badVideos {
		resp, text := clipRequest(t, http.MethodPost, base+"/api/clips", alice.Token, tc.payload)
		if resp.StatusCode != http.StatusBadRequest {
			t.Errorf("%s: status %d, want 400: %s", tc.name, resp.StatusCode, text)
		}
		if !strings.Contains(text, tc.want) {
			t.Errorf("%s: error %q does not mention %q", tc.name, text, tc.want)
		}
	}

	// Invalid game-audio payloads are rejected the same way, before transcoding.
	badGames := []struct {
		name    string
		payload []byte
		want    string
	}{
		{"not a wav", clipVideoJSONPayloadWithGame(t, "Bad game", "", 10, validDemo, nil, []byte("RIFF\x24\x00\x00\x00AVI not wav"), avi, 0), "game_audio_base64"},
		{"too short game", clipVideoJSONPayloadWithGame(t, "Short game", "", 10, validDemo, nil, []byte("RIFF"), avi, 0), "game_audio_base64"},
		{"invalid game base64", []byte(`{"title":"Bad game b64","map":"","duration_seconds":10,"demo_base64":"` + base64.StdEncoding.EncodeToString(validDemo) + `","game_audio_base64":"***not-base64***"}`), "game_audio_base64"},
	}
	for _, tc := range badGames {
		resp, text := clipRequest(t, http.MethodPost, base+"/api/clips", alice.Token, tc.payload)
		if resp.StatusCode != http.StatusBadRequest {
			t.Errorf("%s: status %d, want 400: %s", tc.name, resp.StatusCode, text)
		}
		if !strings.Contains(text, tc.want) {
			t.Errorf("%s: error %q does not mention %q", tc.name, text, tc.want)
		}
	}
	bigGame := make([]byte, maxClipGameAudioBytes+1)
	copy(bigGame, "RIFF")
	copy(bigGame[8:12], "WAVE")
	resp, text := clipRequest(t, http.MethodPost, base+"/api/clips", alice.Token,
		clipVideoJSONPayloadWithGame(t, "Big game", "", 10, validDemo, nil, bigGame, avi, 0))
	if resp.StatusCode != http.StatusBadRequest || !strings.Contains(text, "game_audio_base64 is too large") {
		t.Errorf("oversized game audio: status %d: %s", resp.StatusCode, text)
	}

	// Decoded video over 128 MiB is rejected (the request is under the 256 MiB body cap).
	bigVideo := make([]byte, maxClipVideoBytes+1)
	copy(bigVideo, "RIFF")
	copy(bigVideo[8:12], "AVI ")
	resp, text = clipRequest(t, http.MethodPost, base+"/api/clips", alice.Token,
		clipVideoJSONPayload(t, "Big video", "", 10, validDemo, nil, bigVideo, 0))
	if resp.StatusCode != http.StatusBadRequest || !strings.Contains(text, "video_base64 is too large") {
		t.Errorf("oversized video: status %d: %s", resp.StatusCode, text)
	}
	if calls != 0 {
		t.Errorf("transcoder called for invalid uploads: %d calls", calls)
	}
	if got := clipList(t, base, alice.Token, ""); len(got.Clips) != 0 || got.Uploaded != 0 {
		t.Fatalf("rejected video uploads created clips: %+v", got)
	}

	// --- transcode failure: the upload still succeeds, stored without video but with its
	// original AVI and game audio intact ---
	clipVideoTranscoder = func(ctx context.Context, ffmpegPath string, avi, voice, game []byte, startMS int) ([]byte, error) {
		calls++
		return nil, errors.New("simulated ffmpeg failure")
	}
	wav := []byte("RIFF\x24\x00\x00\x00WAVEfmt data")
	game := []byte("RIFF\x24\x00\x00\x00WAVEfmt fallback game audio")
	resp, text = clipRequest(t, http.MethodPost, base+"/api/clips", alice.Token,
		clipVideoJSONPayloadWithGame(t, "Fallback clip", "ctf_Mint", 20, validDemo, wav, game, avi, 0))
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("upload with failing transcode: status %d: %s", resp.StatusCode, text)
	}
	var upload clipUploadResponse
	if err := json.Unmarshal([]byte(text), &upload); err != nil {
		t.Fatalf("decode fallback upload: %v: %s", err, text)
	}
	clip := upload.Clip
	if clip.HasVideo || clip.VideoSize != 0 || !clip.HasVoice || clip.VoiceSize != len(wav) || clip.DemoSize != len(validDemo) ||
		!clip.HasSource || clip.SourceSize != len(avi) || !clip.HasGameAudio || clip.GameAudioSize != len(game) {
		t.Errorf("fallback clip = %+v, want no video but intact demo/voice/source/game audio", clip)
	}
	if calls != 1 {
		t.Errorf("transcoder calls after fallback upload = %d, want 1", calls)
	}
	if n := clipVideoLengthInDB(t, st, clip.ID); n != 0 {
		t.Errorf("fallback clip stored %d video bytes, want none", n)
	}
	if n := clipSourceLengthInDB(t, st, clip.ID); n != len(avi) {
		t.Errorf("fallback clip stored %d source bytes, want %d", n, len(avi))
	}
	if n := clipGameAudioLengthInDB(t, st, clip.ID); n != len(game) {
		t.Errorf("fallback clip stored %d game audio bytes, want %d", n, len(game))
	}
	if resp, text := clipRequest(t, http.MethodGet, fmt.Sprintf("%s/api/clips/%d/video", base, clip.ID), "", nil); resp.StatusCode != http.StatusNotFound {
		t.Errorf("video of a failed transcode: status %d %s", resp.StatusCode, text)
	}
	// The original AVI and game audio are still downloadable when the MP4 failed.
	if resp, raw := clipVideoRequest(t, http.MethodGet, fmt.Sprintf("%s/api/clips/%d/source", base, clip.ID), nil); resp.StatusCode != http.StatusOK || !bytes.Equal(raw, avi) {
		t.Errorf("source of a failed transcode: status %d, %d bytes", resp.StatusCode, len(raw))
	}
	if resp, raw := clipVideoRequest(t, http.MethodGet, fmt.Sprintf("%s/api/clips/%d/game", base, clip.ID), nil); resp.StatusCode != http.StatusOK || !bytes.Equal(raw, game) {
		t.Errorf("game audio of a failed transcode: status %d, %d bytes", resp.StatusCode, len(raw))
	}
	listed := clipList(t, base, alice.Token, "")
	if len(listed.Clips) != 1 || listed.Clips[0].HasVideo || listed.Clips[0].VideoSize != 0 ||
		!listed.Clips[0].HasSource || listed.Clips[0].SourceSize != len(avi) ||
		!listed.Clips[0].HasGameAudio || listed.Clips[0].GameAudioSize != len(game) {
		t.Errorf("listed fallback clip = %+v", listed.Clips)
	}
	clipsHTML := body(t, get(t, newWebClient(t), base+"/clips"))
	if !strings.Contains(clipsHTML, "video unavailable — download the demo") {
		t.Error("/clips fallback clip is missing the video-unavailable note")
	}
	if strings.Contains(clipsHTML, fmt.Sprintf(`src="/api/clips/%d/video"`, clip.ID)) {
		t.Error("/clips renders a video player for a clip whose transcode failed")
	}

	// A transcoder that returns no bytes without an error is treated the same way.
	clipVideoTranscoder = func(ctx context.Context, ffmpegPath string, avi, voice, game []byte, startMS int) ([]byte, error) {
		calls++
		return nil, nil
	}
	resp, text = clipRequest(t, http.MethodPost, base+"/api/clips", bob.Token,
		clipVideoJSONPayload(t, "Empty transcode", "", 10, validDemo, nil, avi, 0))
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("upload with empty transcode: status %d: %s", resp.StatusCode, text)
	}
	var emptyUpload clipUploadResponse
	if err := json.Unmarshal([]byte(text), &emptyUpload); err != nil {
		t.Fatal(err)
	}
	if emptyUpload.Clip.HasVideo || emptyUpload.Clip.VideoSize != 0 ||
		!emptyUpload.Clip.HasSource || emptyUpload.Clip.SourceSize != len(avi) || emptyUpload.Clip.HasGameAudio {
		t.Errorf("empty transcode clip = %+v, want no video but the source AVI", emptyUpload.Clip)
	}
	if n := clipSourceLengthInDB(t, st, emptyUpload.Clip.ID); n != len(avi) {
		t.Errorf("empty transcode clip stored %d source bytes, want %d", n, len(avi))
	}

	// --- missing ffmpeg binary: the real transcoder fails; the upload still succeeds ---
	clipVideoTranscoder = transcodeClipVideo
	srv.cfg.FFmpegPath = filepath.Join(t.TempDir(), "no-such-ffmpeg")
	resp, text = clipRequest(t, http.MethodPost, base+"/api/clips", carol.Token,
		clipVideoJSONPayload(t, "No ffmpeg", "", 10, validDemo, nil, avi, 0))
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("upload with missing ffmpeg: status %d: %s", resp.StatusCode, text)
	}
	var noFFmpeg clipUploadResponse
	if err := json.Unmarshal([]byte(text), &noFFmpeg); err != nil {
		t.Fatal(err)
	}
	if noFFmpeg.Clip.HasVideo || noFFmpeg.Clip.VideoSize != 0 ||
		!noFFmpeg.Clip.HasSource || noFFmpeg.Clip.SourceSize != len(avi) || noFFmpeg.Clip.HasGameAudio {
		t.Errorf("clip uploaded while ffmpeg is missing = %+v, want no video but the source AVI", noFFmpeg.Clip)
	}
	if n := clipSourceLengthInDB(t, st, noFFmpeg.Clip.ID); n != len(avi) {
		t.Errorf("missing-ffmpeg clip stored %d source bytes, want %d", n, len(avi))
	}
	if got := clipList(t, base, alice.Token, ""); got.Uploaded != 1 || len(got.Clips) != 3 {
		t.Errorf("list after fallbacks: alice uploaded %d, clips %d, want 1 and 3", got.Uploaded, len(got.Clips))
	}
	if got := clipList(t, base, bob.Token, ""); got.Uploaded != 1 {
		t.Errorf("bob uploaded %d after fallbacks, want 1", got.Uploaded)
	}
	if got := clipList(t, base, carol.Token, ""); got.Uploaded != 1 {
		t.Errorf("carol uploaded %d after fallbacks, want 1", got.Uploaded)
	}
}

// TestClipVideoAtDecodedCapAccepted checks the boundary the other way: a video of exactly
// the 128 MiB decoded cap is accepted and stored whole. Its base64 is about 171 MiB, so it
// must also pass the 256 MiB request body cap; one byte more is rejected in
// TestClipVideoValidationAndFallback.
func TestClipVideoAtDecodedCapAccepted(t *testing.T) {
	ts, _, st := newTestServer(t)
	base := ts.URL
	alice := registerAccount(t, ts, "Alice", "correct horse battery")

	original := clipVideoTranscoder
	defer func() { clipVideoTranscoder = original }()
	gotAVI := 0
	clipVideoTranscoder = func(ctx context.Context, ffmpegPath string, avi, voice, game []byte, startMS int) ([]byte, error) {
		gotAVI = len(avi)
		return []byte("FAKEMP4"), nil
	}

	// A fake 1080p-sized MJPEG AVI at the 128 MiB decoded limit: a valid RIFF/AVI header
	// and filler up to the cap. The stub transcoder does not parse the contents.
	avi := make([]byte, maxClipVideoBytes)
	copy(avi, "RIFF")
	copy(avi[8:12], "AVI ")
	payload := clipVideoJSONPayload(t, "Max video", "", 30, []byte("SRDM-demo"), nil, avi, 0)
	if len(payload) >= maxClipUploadBody {
		t.Fatalf("test request is %d bytes, want under the %d-byte body cap", len(payload), maxClipUploadBody)
	}
	resp, text := clipRequest(t, http.MethodPost, base+"/api/clips", alice.Token, payload)
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("upload at the 128 MiB video cap: status %d: %s", resp.StatusCode, text)
	}
	var upload clipUploadResponse
	if err := json.Unmarshal([]byte(text), &upload); err != nil {
		t.Fatalf("decode upload at the video cap: %v: %s", err, text)
	}
	clip := upload.Clip
	if !clip.HasVideo || clip.VideoSize != len("FAKEMP4") || !clip.HasSource || clip.SourceSize != maxClipVideoBytes {
		t.Errorf("clip at the video cap = %+v, want a fake MP4 and the full 128 MiB source", clip)
	}
	if gotAVI != maxClipVideoBytes {
		t.Errorf("transcoder got %d AVI bytes, want %d", gotAVI, maxClipVideoBytes)
	}
	if n := clipSourceLengthInDB(t, st, clip.ID); n != maxClipVideoBytes {
		t.Errorf("stored source = %d bytes, want %d", n, maxClipVideoBytes)
	}
}

func TestClipSourceAndGameAudioEndpoints(t *testing.T) {
	ts, _, st := newTestServer(t)
	base := ts.URL
	alice := registerAccount(t, ts, "Alice", "correct horse battery")
	bob := registerAccount(t, ts, "Bob", "correct horse battery")
	carol := registerAccount(t, ts, "Carol", "correct horse battery")
	dave := registerAccount(t, ts, "Dave", "correct horse battery")
	erin := registerAccount(t, ts, "Erin", "correct horse battery")

	original := clipVideoTranscoder
	defer func() { clipVideoTranscoder = original }()

	fakeMP4 := []byte("\x00\x00\x00\x18ftypmp42\x00\x00\x00\x00mp42isom fake mp4 for source/game")
	var transcodeErr error
	clipVideoTranscoder = func(ctx context.Context, ffmpegPath string, avi, voice, game []byte, startMS int) ([]byte, error) {
		if transcodeErr != nil {
			return nil, transcodeErr
		}
		return append([]byte(nil), fakeMP4...), nil
	}

	demo := []byte("SRDM-source-demo")
	wav := []byte("RIFF\x24\x00\x00\x00WAVEfmt voice-data")
	game := []byte("RIFF\x24\x00\x00\x00WAVEfmt game-audio-data")
	avi := clipTestAVI("frame-one", "frame-two")
	const cacheControl = "public, max-age=31536000, immutable"

	upload := func(t *testing.T, token string, payload []byte) store.Clip {
		t.Helper()
		resp, text := clipRequest(t, http.MethodPost, base+"/api/clips", token, payload)
		if resp.StatusCode != http.StatusCreated {
			t.Fatalf("upload: status %d: %s", resp.StatusCode, text)
		}
		var envelope map[string]json.RawMessage
		if err := json.Unmarshal([]byte(text), &envelope); err != nil {
			t.Fatalf("decode upload envelope: %v: %s", err, text)
		}
		assertClipJSONKeys(t, envelope["clip"], "source/game upload clip")
		var out clipUploadResponse
		if err := json.Unmarshal([]byte(text), &out); err != nil {
			t.Fatalf("decode upload: %v: %s", err, text)
		}
		return out.Clip
	}

	// checkMedia exercises one raw media endpoint: full GET, headers, Range (partial
	// content), unsatisfiable Range and HEAD.
	checkMedia := func(t *testing.T, id int64, kind, wantType, wantExt string, wantBody []byte) {
		t.Helper()
		target := fmt.Sprintf("%s/api/clips/%d/%s", base, id, kind)
		resp, raw := clipVideoRequest(t, http.MethodGet, target, nil)
		if resp.StatusCode != http.StatusOK || !bytes.Equal(raw, wantBody) {
			t.Fatalf("%s GET: status %d, %d bytes, want %d", kind, resp.StatusCode, len(raw), len(wantBody))
		}
		if ct := resp.Header.Get("Content-Type"); ct != wantType {
			t.Errorf("%s Content-Type = %q, want %q", kind, ct, wantType)
		}
		if cd := resp.Header.Get("Content-Disposition"); cd != fmt.Sprintf(`inline; filename="clip-%d.%s"`, id, wantExt) {
			t.Errorf("%s Content-Disposition = %q", kind, cd)
		}
		if cc := resp.Header.Get("Cache-Control"); cc != cacheControl {
			t.Errorf("%s Cache-Control = %q, want %q", kind, cc, cacheControl)
		}
		if ar := resp.Header.Get("Accept-Ranges"); ar != "bytes" {
			t.Errorf("%s Accept-Ranges = %q, want bytes", kind, ar)
		}
		if cl := resp.Header.Get("Content-Length"); cl != strconv.Itoa(len(wantBody)) {
			t.Errorf("%s Content-Length = %q, want %d", kind, cl, len(wantBody))
		}
		// A player can seek: first bytes, an open-ended range and a suffix range.
		resp, raw = clipVideoRequest(t, http.MethodGet, target, map[string]string{"Range": "bytes=0-3"})
		if resp.StatusCode != http.StatusPartialContent || !bytes.Equal(raw, wantBody[:4]) {
			t.Errorf("%s Range 0-3: status %d body %q", kind, resp.StatusCode, raw)
		}
		if cr := resp.Header.Get("Content-Range"); cr != fmt.Sprintf("bytes 0-3/%d", len(wantBody)) {
			t.Errorf("%s Range 0-3 Content-Range = %q", kind, cr)
		}
		if ct := resp.Header.Get("Content-Type"); ct != wantType {
			t.Errorf("%s Range 0-3 Content-Type = %q", kind, ct)
		}
		resp, raw = clipVideoRequest(t, http.MethodGet, target, map[string]string{"Range": "bytes=4-"})
		if resp.StatusCode != http.StatusPartialContent || !bytes.Equal(raw, wantBody[4:]) {
			t.Errorf("%s Range 4-: status %d body %q", kind, resp.StatusCode, raw)
		}
		resp, raw = clipVideoRequest(t, http.MethodGet, target, map[string]string{"Range": "bytes=-5"})
		if resp.StatusCode != http.StatusPartialContent || !bytes.Equal(raw, wantBody[len(wantBody)-5:]) {
			t.Errorf("%s Range -5: status %d body %q", kind, resp.StatusCode, raw)
		}
		resp, _ = clipVideoRequest(t, http.MethodGet, target, map[string]string{"Range": "bytes=999999-"})
		if resp.StatusCode != http.StatusRequestedRangeNotSatisfiable {
			t.Errorf("%s unsatisfiable Range: status %d, want 416", kind, resp.StatusCode)
		}
		// HEAD advertises the size and type without a body.
		resp, raw = clipVideoRequest(t, http.MethodHead, target, nil)
		if resp.StatusCode != http.StatusOK || len(raw) != 0 || resp.Header.Get("Content-Length") != strconv.Itoa(len(wantBody)) {
			t.Errorf("%s HEAD: status %d body %d Content-Length %q", kind, resp.StatusCode, len(raw), resp.Header.Get("Content-Length"))
		}
		if ct := resp.Header.Get("Content-Type"); ct != wantType {
			t.Errorf("%s HEAD Content-Type = %q", kind, ct)
		}
	}

	// --- 1) Full upload: the original AVI and game-audio WAV are stored beside the MP4 ---
	clip1 := upload(t, alice.Token, clipVideoJSONPayloadWithGame(t, "Full media", "ctf_Mint", 30, demo, wav, game, avi, 1500))
	if !clip1.HasVideo || clip1.VideoSize != len(fakeMP4) || !clip1.HasVoice || clip1.VoiceSize != len(wav) ||
		!clip1.HasSource || clip1.SourceSize != len(avi) || !clip1.HasGameAudio || clip1.GameAudioSize != len(game) {
		t.Fatalf("full upload flags/sizes = %+v", clip1)
	}
	if got := clipVideoLengthInDB(t, st, clip1.ID); got != len(fakeMP4) {
		t.Errorf("stored video length = %d, want the MP4 length %d", got, len(fakeMP4))
	}
	if got := clipSourceLengthInDB(t, st, clip1.ID); got != len(avi) {
		t.Errorf("stored source length = %d, want the AVI length %d", got, len(avi))
	}
	if got := clipGameAudioLengthInDB(t, st, clip1.ID); got != len(game) {
		t.Errorf("stored game_audio length = %d, want the WAV length %d", got, len(game))
	}
	// The website still gets the transcoded MP4 from /video.
	if resp, raw := clipVideoRequest(t, http.MethodGet, fmt.Sprintf("%s/api/clips/%d/video", base, clip1.ID), nil); resp.StatusCode != http.StatusOK || !bytes.Equal(raw, fakeMP4) {
		t.Errorf("video GET = status %d, %d bytes; want the transcoded MP4", resp.StatusCode, len(raw))
	}
	// The game client gets the exact original AVI and game WAV, with Range/HEAD support.
	checkMedia(t, clip1.ID, "source", "video/x-msvideo", "avi", avi)
	checkMedia(t, clip1.ID, "game", "audio/wav", "wav", game)

	// --- 2) Video without voice or game audio: source is served, /game is 404 ---
	clip2 := upload(t, bob.Token, clipVideoJSONPayload(t, "Video only", "ctf_Mint", 20, demo, nil, avi, 0))
	if !clip2.HasVideo || !clip2.HasSource || clip2.SourceSize != len(avi) || clip2.HasGameAudio || clip2.GameAudioSize != 0 {
		t.Errorf("video-only upload = %+v", clip2)
	}
	if got := clipGameAudioLengthInDB(t, st, clip2.ID); got != 0 {
		t.Errorf("video-only clip stored %d game audio bytes, want none", got)
	}
	checkMedia(t, clip2.ID, "source", "video/x-msvideo", "avi", avi)
	if resp, text := clipRequest(t, http.MethodGet, fmt.Sprintf("%s/api/clips/%d/game", base, clip2.ID), "", nil); resp.StatusCode != http.StatusNotFound {
		t.Errorf("game of a video-only clip: status %d %s", resp.StatusCode, text)
	}

	// --- 3) Legacy-style clip with no video upload: neither source nor game audio exists ---
	clip3 := clipUploadOK(t, base, carol.Token, "No video upload", "ctf_Mint", 10, demo, wav)
	if clip3.HasVideo || clip3.HasSource || clip3.SourceSize != 0 || clip3.HasGameAudio || clip3.GameAudioSize != 0 {
		t.Errorf("clip uploaded without video = %+v", clip3)
	}
	if got := clipSourceLengthInDB(t, st, clip3.ID); got != 0 {
		t.Errorf("clip without video stored %d source bytes, want none", got)
	}
	for _, kind := range []string{"source", "game"} {
		if resp, text := clipRequest(t, http.MethodGet, fmt.Sprintf("%s/api/clips/%d/%s", base, clip3.ID, kind), "", nil); resp.StatusCode != http.StatusNotFound {
			t.Errorf("%s of a clip without video: status %d %s", kind, resp.StatusCode, text)
		}
	}

	// --- 4) Failed transcode: 201, no MP4, but the source AVI and game audio are kept and served ---
	transcodeErr = errors.New("simulated ffmpeg failure")
	clip4 := upload(t, dave.Token, clipVideoJSONPayloadWithGame(t, "Failed transcode", "ctf_Mint", 25, demo, wav, game, avi, 0))
	if clip4.HasVideo || clip4.VideoSize != 0 || !clip4.HasSource || clip4.SourceSize != len(avi) ||
		!clip4.HasGameAudio || clip4.GameAudioSize != len(game) {
		t.Fatalf("failed-transcode upload = %+v", clip4)
	}
	if got := clipVideoLengthInDB(t, st, clip4.ID); got != 0 {
		t.Errorf("failed-transcode clip stored %d video bytes, want none", got)
	}
	if got := clipSourceLengthInDB(t, st, clip4.ID); got != len(avi) {
		t.Errorf("failed-transcode clip stored %d source bytes, want %d", got, len(avi))
	}
	if got := clipGameAudioLengthInDB(t, st, clip4.ID); got != len(game) {
		t.Errorf("failed-transcode clip stored %d game audio bytes, want %d", got, len(game))
	}
	if resp, text := clipRequest(t, http.MethodGet, fmt.Sprintf("%s/api/clips/%d/video", base, clip4.ID), "", nil); resp.StatusCode != http.StatusNotFound {
		t.Errorf("video of a failed transcode: status %d %s", resp.StatusCode, text)
	}
	checkMedia(t, clip4.ID, "source", "video/x-msvideo", "avi", avi)
	checkMedia(t, clip4.ID, "game", "audio/wav", "wav", game)

	// --- 5) Game audio on its own, without a video: /game works, /source is 404 ---
	transcodeErr = nil
	clip5 := upload(t, erin.Token, clipVideoJSONPayloadWithGame(t, "Game audio only", "ctf_Mint", 15, demo, nil, game, nil, 0))
	if clip5.HasVideo || clip5.HasSource || clip5.SourceSize != 0 || !clip5.HasGameAudio || clip5.GameAudioSize != len(game) {
		t.Errorf("game-audio-only upload = %+v", clip5)
	}
	checkMedia(t, clip5.ID, "game", "audio/wav", "wav", game)
	if resp, text := clipRequest(t, http.MethodGet, fmt.Sprintf("%s/api/clips/%d/source", base, clip5.ID), "", nil); resp.StatusCode != http.StatusNotFound {
		t.Errorf("source of a game-audio-only clip: status %d %s", resp.StatusCode, text)
	}

	// Missing and non-numeric ids are 404 on both endpoints.
	for _, target := range []string{
		base + "/api/clips/99999/source", base + "/api/clips/abc/source",
		base + "/api/clips/99999/game", base + "/api/clips/abc/game",
	} {
		if resp, text := clipRequest(t, http.MethodGet, target, "", nil); resp.StatusCode != http.StatusNotFound {
			t.Errorf("GET %s: status %d %s", target, resp.StatusCode, text)
		}
	}

	// --- Listing exposes has_source/source_size and has_game_audio/game_audio_size ---
	resp, listText := clipRequest(t, http.MethodGet, base+"/api/clips", "", nil)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("list: status %d: %s", resp.StatusCode, listText)
	}
	var rawList struct {
		Clips    []json.RawMessage `json:"clips"`
		Featured json.RawMessage   `json:"featured"`
	}
	if err := json.Unmarshal([]byte(listText), &rawList); err != nil {
		t.Fatalf("decode raw list: %v: %s", err, listText)
	}
	if len(rawList.Clips) != 5 {
		t.Fatalf("list clips = %d, want 5", len(rawList.Clips))
	}
	for i, rawClip := range rawList.Clips {
		assertClipJSONKeys(t, rawClip, fmt.Sprintf("list clip %d", i))
	}
	assertClipJSONKeys(t, rawList.Featured, "list featured")
	type mediaExpect struct {
		hasSource  bool
		sourceSize int
		hasGame    bool
		gameSize   int
	}
	expected := map[int64]mediaExpect{
		clip1.ID: {true, len(avi), true, len(game)},
		clip2.ID: {true, len(avi), false, 0},
		clip3.ID: {false, 0, false, 0},
		clip4.ID: {true, len(avi), true, len(game)},
		clip5.ID: {false, 0, true, len(game)},
	}
	list := clipList(t, base, "", "")
	for _, c := range list.Clips {
		want, ok := expected[c.ID]
		if !ok {
			t.Errorf("unexpected clip %d in list", c.ID)
			continue
		}
		if c.HasSource != want.hasSource || c.SourceSize != want.sourceSize ||
			c.HasGameAudio != want.hasGame || c.GameAudioSize != want.gameSize {
			t.Errorf("listed clip %d: has_source=%v source_size=%d has_game_audio=%v game_audio_size=%d, want %+v",
				c.ID, c.HasSource, c.SourceSize, c.HasGameAudio, c.GameAudioSize, want)
		}
	}
}

func TestClipFeaturedAndNewsExposeSourceGameAudio(t *testing.T) {
	ts, _, _ := newTestServer(t)
	base := ts.URL
	alice := registerAccount(t, ts, "Alice", "correct horse battery")

	original := clipVideoTranscoder
	defer func() { clipVideoTranscoder = original }()
	fakeMP4 := []byte("\x00\x00\x00\x18ftypmp42 fake mp4 for featured media")
	clipVideoTranscoder = func(ctx context.Context, ffmpegPath string, avi, voice, game []byte, startMS int) ([]byte, error) {
		return append([]byte(nil), fakeMP4...), nil
	}

	demo := []byte("SRDM-featured-demo")
	game := []byte("RIFF\x24\x00\x00\x00WAVEfmt featured game audio")
	avi := clipTestAVI("featured-frame")
	resp, text := clipRequest(t, http.MethodPost, base+"/api/clips", alice.Token,
		clipVideoJSONPayloadWithGame(t, "Featured media", "ctf_Mint", 20, demo, nil, game, avi, 0))
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("upload featured clip: status %d: %s", resp.StatusCode, text)
	}
	var upload clipUploadResponse
	if err := json.Unmarshal([]byte(text), &upload); err != nil {
		t.Fatal(err)
	}
	clip := upload.Clip

	// GET /api/clips/featured carries the source/game-audio flags and sizes.
	resp, text = clipRequest(t, http.MethodGet, base+"/api/clips/featured", "", nil)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("featured: status %d: %s", resp.StatusCode, text)
	}
	var rawFeatured struct {
		Clip json.RawMessage `json:"clip"`
	}
	if err := json.Unmarshal([]byte(text), &rawFeatured); err != nil {
		t.Fatalf("decode raw featured: %v: %s", err, text)
	}
	assertClipJSONKeys(t, rawFeatured.Clip, "featured clip")
	featured := clipFeatured(t, base, "")
	if featured.Clip == nil || featured.Clip.ID != clip.ID {
		t.Fatalf("featured clip = %+v, want %d", featured.Clip, clip.ID)
	}
	if !featured.Clip.HasSource || featured.Clip.SourceSize != len(avi) ||
		!featured.Clip.HasGameAudio || featured.Clip.GameAudioSize != len(game) ||
		!featured.Clip.HasVideo || featured.Clip.VideoSize != len(fakeMP4) {
		t.Errorf("featured clip fields = %+v", featured.Clip)
	}

	// GET /api/news featured_clip carries the same fields.
	resp, text = clipRequest(t, http.MethodGet, base+"/api/news", "", nil)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("news: status %d: %s", resp.StatusCode, text)
	}
	var rawNews struct {
		FeaturedClip json.RawMessage `json:"featured_clip"`
	}
	if err := json.Unmarshal([]byte(text), &rawNews); err != nil {
		t.Fatalf("decode raw news: %v: %s", err, text)
	}
	assertClipJSONKeys(t, rawNews.FeaturedClip, "news featured_clip")
	var news newsResponse
	if err := json.Unmarshal([]byte(text), &news); err != nil {
		t.Fatal(err)
	}
	if news.FeaturedClip == nil || news.FeaturedClip.ID != clip.ID {
		t.Fatalf("news featured_clip = %+v, want %d", news.FeaturedClip, clip.ID)
	}
	if !news.FeaturedClip.HasSource || news.FeaturedClip.SourceSize != len(avi) ||
		!news.FeaturedClip.HasGameAudio || news.FeaturedClip.GameAudioSize != len(game) {
		t.Errorf("news featured_clip fields = %+v", news.FeaturedClip)
	}
}
