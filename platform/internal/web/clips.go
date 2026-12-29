package web

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"soldatreloaded/platform/internal/store"
)

// Upload limits for clips. The request cap covers the JSON envelope (base64 expands the
// binary payloads). New clients render the website's MP4 themselves: their AVI is at
// most 128 MiB and the MP4 at most 32 MiB, with 10 MiB of game audio, 8 MiB of voice and
// a 6 MiB demo, under 246 MiB once base64-encoded. Older clients send only the AVI
// (up to 128 MiB) and the platform transcodes it. The decoded caps apply to the actual
// demo, voice, audio, AVI and MP4 bytes.
const (
	maxClipUploadBody     = 256 << 20 // JSON request body at most 256 MiB
	maxClipDemoBytes      = 6 << 20   // decoded demo (.srdm) at most 6 MiB
	maxClipVoiceBytes     = 8 << 20   // decoded voice (WAV) at most 8 MiB
	maxClipGameAudioBytes = 10 << 20  // decoded game audio (WAV) at most 10 MiB
	maxClipVideoBytes     = 128 << 20 // decoded uploaded video (MJPEG AVI) at most 128 MiB
	maxClipMP4Bytes       = 32 << 20  // decoded client-encoded web video (MP4) at most 32 MiB
	maxClipVideoStartMS   = 120000    // video_start_ms: where in the clip the video starts
	maxClipTitleRunes     = 80
	maxClipMapRunes       = 64
	minClipDuration       = 1
	maxClipDuration       = 120
	// clipUploadDeadline is how long a clip upload request may take to arrive and be
	// transcoded. It replaces the server's default 10 s read / 30 s write deadlines for
	// POST /api/clips only, so a 256 MiB body and up to 120 s of ffmpeg still finish.
	clipUploadDeadline = 10 * time.Minute
	// clipMediaCacheControl marks the raw source AVI and game-audio WAV immutable: a clip's
	// bytes never change once uploaded, so clients and proxies may cache them for a year.
	clipMediaCacheControl = "public, max-age=31536000, immutable"
)

type clipUploadRequest struct {
	Title           string `json:"title"`
	Map             string `json:"map"`
	DurationSeconds int    `json:"duration_seconds"`
	DemoBase64      string `json:"demo_base64"`
	VoiceBase64     string `json:"voice_base64"`
	GameAudioBase64 string `json:"game_audio_base64"`
	VideoBase64     string `json:"video_base64"`
	MP4Base64       string `json:"mp4_base64"`
	VideoStartMS    int    `json:"video_start_ms"`
}

type clipUploadInput struct {
	Title        string
	Map          string
	Duration     int
	Demo         []byte
	Voice        []byte
	GameAudio    []byte
	Video        []byte
	MP4          []byte
	VideoStartMS int
}

type clipListResponse struct {
	Clips        []store.Clip `json:"clips"`
	Featured     *store.Clip  `json:"featured"`
	Week         string       `json:"week"`
	MaxPerPlayer int          `json:"max_per_player"`
	Uploaded     int          `json:"uploaded"`
}

type clipFeaturedResponse struct {
	Clip *store.Clip `json:"clip"`
	Week string      `json:"week"`
}

type clipUploadResponse struct {
	Clip store.Clip `json:"clip"`
}

type clipReportResponse struct {
	Reports int  `json:"reports"`
	Removed bool `json:"removed"`
}

// featuredClipView is the data the shared featured-clip card partial needs.
type featuredClipView struct {
	Clip *store.Clip
	Week string
}

type clipsPageData struct {
	Base
	Clips        []store.Clip
	Featured     featuredClipView
	MaxPerPlayer int
	Uploaded     int
	Notice       string
	Error        string
}

// clipViewerKey is the identity a clip query uses: the account for a signed-in viewer, or
// the client IP for a guest. viewerID is 0 for guests; reporter is the opaque key stored
// in clip_reports so one reporter counts once per clip.
func (s *Server) clipViewerKey(r *http.Request, account *store.Account) (viewerID int64, reporter string) {
	if account != nil {
		return account.ID, store.ClipReporterAccount(account.ID)
	}
	return 0, store.ClipReporterIP(s.clientIP(r))
}

// optionalBearerAccount returns the token's account, or nil when there is no usable
// Authorization: Bearer token. Clip listings, featured and reporting work signed out.
func (s *Server) optionalBearerAccount(r *http.Request) *store.Account {
	account, err := s.bearerAccount(r)
	if err != nil {
		return nil
	}
	return account
}

func clipIDFromRequest(r *http.Request) (int64, bool) {
	id, err := strconv.ParseInt(strings.TrimSpace(r.PathValue("id")), 10, 64)
	if err != nil || id <= 0 {
		return 0, false
	}
	return id, true
}

// parseClipLimit reads ?limit=, defaulting to 50 for missing or non-positive values and
// clamping the rest to 1..200.
func parseClipLimit(raw string) int {
	n, err := strconv.Atoi(strings.TrimSpace(raw))
	if err != nil || n <= 0 {
		return store.DefaultClipLimit
	}
	return store.NormalizeClipLimit(n)
}

func clipLimitMessage() string {
	return fmt.Sprintf("you already have %d clip (the maximum is %d); delete it on the website or in the Clips tab before uploading another",
		store.MaxClipsPerAccount, store.MaxClipsPerAccount)
}

// writeClipJSONError reports a body that could not be decoded as JSON, distinguishing the
// maxClipUploadBody request cap from malformed input.
func writeClipJSONError(w http.ResponseWriter, err error, fallback string) {
	var tooLarge *http.MaxBytesError
	if errors.As(err, &tooLarge) {
		writeError(w, http.StatusRequestEntityTooLarge,
			fmt.Sprintf("clip upload is too large: the request may be at most %d MiB", maxClipUploadBody>>20))
		return
	}
	writeError(w, http.StatusBadRequest, fallback)
}

// decodeClipBase64 decodes one of the base64 payload fields and enforces its decoded byte
// cap. It accepts standard padded base64 and unpadded standard base64. An empty message
// means success; an empty input returns nil bytes and no message, which callers handle.
func decodeClipBase64(field, raw string, maxBytes int) ([]byte, string) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return nil, ""
	}
	valueName := strings.TrimSuffix(field, "_base64")
	tooLarge := fmt.Sprintf("%s is too large: decoded %s must be at most %d MiB", field, valueName, maxBytes>>20)
	// Reject clearly oversized encodings before allocating the decoded buffer.
	if len(raw) > base64.StdEncoding.EncodedLen(maxBytes)+4 {
		return nil, tooLarge
	}
	decoded, err := base64.StdEncoding.DecodeString(raw)
	if err != nil {
		decoded, err = base64.RawStdEncoding.DecodeString(raw)
		if err != nil {
			return nil, field + " is not valid base64"
		}
	}
	if len(decoded) > maxBytes {
		return nil, tooLarge
	}
	return decoded, ""
}

// validateClipUpload checks the upload fields against the clip contract. It writes the 400
// response itself and returns ok=false when anything is invalid.
func validateClipUpload(w http.ResponseWriter, req clipUploadRequest) (clipUploadInput, bool) {
	var in clipUploadInput
	title := strings.TrimSpace(req.Title)
	if n := utf8.RuneCountInString(title); n < 1 || n > maxClipTitleRunes {
		writeError(w, http.StatusBadRequest, fmt.Sprintf("title must be 1 to %d characters", maxClipTitleRunes))
		return in, false
	}
	mapName := strings.TrimSpace(req.Map)
	if utf8.RuneCountInString(mapName) > maxClipMapRunes {
		writeError(w, http.StatusBadRequest, fmt.Sprintf("map must be at most %d characters", maxClipMapRunes))
		return in, false
	}
	if req.DurationSeconds < minClipDuration || req.DurationSeconds > maxClipDuration {
		writeError(w, http.StatusBadRequest, fmt.Sprintf("duration_seconds must be between %d and %d", minClipDuration, maxClipDuration))
		return in, false
	}
	demo, message := decodeClipBase64("demo_base64", req.DemoBase64, maxClipDemoBytes)
	if message != "" {
		writeError(w, http.StatusBadRequest, message)
		return in, false
	}
	if len(demo) == 0 {
		writeError(w, http.StatusBadRequest, "demo_base64 is required and must not be empty")
		return in, false
	}
	var voice []byte
	if strings.TrimSpace(req.VoiceBase64) != "" {
		decoded, message := decodeClipBase64("voice_base64", req.VoiceBase64, maxClipVoiceBytes)
		if message != "" {
			writeError(w, http.StatusBadRequest, message)
			return in, false
		}
		if len(decoded) > 0 {
			if !bytes.HasPrefix(decoded, []byte("RIFF")) {
				writeError(w, http.StatusBadRequest, "voice_base64 must be a WAV file: the decoded voice must start with RIFF")
				return in, false
			}
			voice = decoded
		}
	}
	if req.VideoStartMS < 0 || req.VideoStartMS > maxClipVideoStartMS {
		writeError(w, http.StatusBadRequest, fmt.Sprintf("video_start_ms must be between 0 and %d", maxClipVideoStartMS))
		return in, false
	}
	var video []byte
	if strings.TrimSpace(req.VideoBase64) != "" {
		decoded, message := decodeClipBase64("video_base64", req.VideoBase64, maxClipVideoBytes)
		if message != "" {
			writeError(w, http.StatusBadRequest, message)
			return in, false
		}
		if len(decoded) > 0 {
			// The client records an MJPEG AVI: RIFF, a 4-byte size, then "AVI ".
			if len(decoded) < 12 || !bytes.Equal(decoded[0:4], []byte("RIFF")) || !bytes.Equal(decoded[8:12], []byte("AVI ")) {
				writeError(w, http.StatusBadRequest, "video_base64 must be an MJPEG AVI: the decoded video must start with RIFF and have AVI at bytes 8..12")
				return in, false
			}
			video = decoded
		}
	}
	in.Title = title
	in.Map = mapName
	in.Duration = req.DurationSeconds
	in.Demo = demo
	in.Voice = voice
	in.Video = video
	// The client's own offline MP4 (H.264/AAC, faststart), when it has one: the platform
	// stores it as the website's video without running ffmpeg.
	if strings.TrimSpace(req.MP4Base64) != "" {
		decoded, message := decodeClipBase64("mp4_base64", req.MP4Base64, maxClipMP4Bytes)
		if message != "" {
			writeError(w, http.StatusBadRequest, message)
			return in, false
		}
		if len(decoded) > 0 {
			if len(decoded) < 12 || !bytes.Equal(decoded[4:8], []byte("ftyp")) {
				writeError(w, http.StatusBadRequest, "mp4_base64 must be an MP4: the decoded video must have ftyp at bytes 4..8")
				return in, false
			}
			in.MP4 = decoded
		}
	}
	in.VideoStartMS = req.VideoStartMS
	// The game's own sounds (48 kHz stereo WAV), optional: it is mixed under the voice in
	// the web video and also stored so the game client can replay the clip's audio.
	var gameAudio []byte
	if strings.TrimSpace(req.GameAudioBase64) != "" {
		decoded, message := decodeClipBase64("game_audio_base64", req.GameAudioBase64, maxClipGameAudioBytes)
		if message != "" {
			writeError(w, http.StatusBadRequest, message)
			return in, false
		}
		if len(decoded) < 12 || string(decoded[0:4]) != "RIFF" || string(decoded[8:12]) != "WAVE" {
			writeError(w, http.StatusBadRequest, "game_audio_base64 must be a WAV file: the decoded audio must start with RIFF and have WAVE at bytes 8..12")
			return in, false
		}
		gameAudio = decoded
	}
	in.GameAudio = gameAudio
	return in, true
}

// apiClipsList is GET /api/clips: the newest clips, the featured clip of the week, the
// upload allowance and (when a valid bearer token is sent) how many clips the account has
// uploaded. Auth is optional, so guests and expired tokens see the guest view.
func (s *Server) apiClipsList(w http.ResponseWriter, r *http.Request) {
	ctx := r.Context()
	account := s.optionalBearerAccount(r)
	viewerID, reporter := s.clipViewerKey(r, account)
	now := time.Now().Unix()
	clips, err := s.store.Clips(ctx, parseClipLimit(r.URL.Query().Get("limit")), viewerID, reporter)
	if err != nil {
		s.log.Error("api clips list", "err", err)
		writeError(w, http.StatusInternalServerError, "could not read the clips")
		return
	}
	featured, week, err := s.store.ClipOfTheWeek(ctx, now, viewerID, reporter)
	if err != nil {
		s.log.Error("api clips featured", "err", err)
		writeError(w, http.StatusInternalServerError, "could not read the clip of the week")
		return
	}
	uploaded := 0
	if account != nil {
		uploaded, err = s.store.CountClipsByAccount(ctx, account.ID)
		if err != nil {
			s.log.Error("api clips uploaded count", "err", err)
			writeError(w, http.StatusInternalServerError, "could not read your clips")
			return
		}
	}
	writeJSON(w, http.StatusOK, clipListResponse{
		Clips:        clips,
		Featured:     featured,
		Week:         week,
		MaxPerPlayer: store.MaxClipsPerAccount,
		Uploaded:     uploaded,
	})
}

// apiClipFeatured is GET /api/clips/featured.
func (s *Server) apiClipFeatured(w http.ResponseWriter, r *http.Request) {
	account := s.optionalBearerAccount(r)
	viewerID, reporter := s.clipViewerKey(r, account)
	featured, week, err := s.store.ClipOfTheWeek(r.Context(), time.Now().Unix(), viewerID, reporter)
	if err != nil {
		s.log.Error("api clip featured", "err", err)
		writeError(w, http.StatusInternalServerError, "could not read the clip of the week")
		return
	}
	writeJSON(w, http.StatusOK, clipFeaturedResponse{Clip: featured, Week: week})
}

// apiClipUpload is POST /api/clips: a signed-in player uploads one clip. The account may
// hold at most store.MaxClipsPerAccount clips at once (409 otherwise).
func (s *Server) apiClipUpload(w http.ResponseWriter, r *http.Request) {
	account, err := s.bearerAccount(r)
	if err != nil {
		writeError(w, http.StatusUnauthorized, "sign in first")
		return
	}
	// A 256 MiB body plus up to two minutes of ffmpeg can outlast the server's default
	// per-connection deadlines; extend them for this request only. ResponseController
	// reports ErrNotSupported on writers that cannot set deadlines (e.g. tests), which is
	// harmless here.
	rc := http.NewResponseController(w)
	deadline := time.Now().Add(clipUploadDeadline)
	_ = rc.SetReadDeadline(deadline)
	_ = rc.SetWriteDeadline(deadline)
	ctx := r.Context()
	uploaded, err := s.store.CountClipsByAccount(ctx, account.ID)
	if err != nil {
		s.log.Error("count clips", "err", err)
		writeError(w, http.StatusInternalServerError, "could not read your clips")
		return
	}
	if uploaded >= store.MaxClipsPerAccount {
		writeError(w, http.StatusConflict, clipLimitMessage())
		return
	}
	var req clipUploadRequest
	r.Body = http.MaxBytesReader(w, r.Body, maxClipUploadBody)
	dec := json.NewDecoder(r.Body)
	if err := dec.Decode(&req); err != nil {
		writeClipJSONError(w, err, "send a JSON object with title, map, duration_seconds, demo_base64 and optional voice_base64, video_base64, mp4_base64, game_audio_base64 and video_start_ms")
		return
	}
	if err := dec.Decode(&struct{}{}); !errors.Is(err, io.EOF) {
		writeClipJSONError(w, err, "send one JSON object")
		return
	}
	input, ok := validateClipUpload(w, req)
	if !ok {
		return
	}
	// The client's MP4 is stored as it came, with no ffmpeg run. An older client's AVI
	// alone still goes through ffmpeg, best-effort: if ffmpeg is missing or fails, the
	// upload still succeeds and the clip is stored without a web video. The original
	// MJPEG AVI and game audio are stored either way, so the game client can still play it.
	video := input.Video
	if len(input.MP4) > 0 {
		video = input.MP4
	} else if len(video) > 0 {
		mp4, transcodeErr := clipVideoTranscoder(ctx, s.cfg.FFmpegPath, video, input.Voice, input.GameAudio, input.VideoStartMS)
		switch {
		case transcodeErr != nil:
			s.log.Warn("clip video transcode failed; storing clip without video", "err", transcodeErr)
			video = nil
		case len(mp4) == 0:
			s.log.Warn("clip video transcode produced no video; storing clip without video")
			video = nil
		default:
			video = mp4
		}
	}
	now := time.Now().Unix()
	clip, err := s.store.CreateClip(ctx, account.ID, account.Username, input.Title, input.Map, input.Duration,
		input.Demo, input.Voice, video, input.Video, input.GameAudio, now)
	if errors.Is(err, store.ErrClipLimit) {
		writeError(w, http.StatusConflict, clipLimitMessage())
		return
	}
	if err != nil {
		s.log.Error("create clip", "err", err)
		writeError(w, http.StatusInternalServerError, "could not save the clip")
		return
	}
	writeJSON(w, http.StatusCreated, clipUploadResponse{Clip: clip})
}

// apiClipDemo is GET /api/clips/{id}/demo: the raw .srdm demo bytes as an attachment.
func (s *Server) apiClipDemo(w http.ResponseWriter, r *http.Request) {
	id, ok := clipIDFromRequest(r)
	if !ok {
		writeError(w, http.StatusNotFound, "no such clip")
		return
	}
	demo, err := s.store.ClipDemo(r.Context(), id)
	if errors.Is(err, store.ErrNotFound) {
		writeError(w, http.StatusNotFound, "no such clip")
		return
	}
	if err != nil {
		s.log.Error("clip demo download", "err", err)
		writeError(w, http.StatusInternalServerError, "could not read the clip")
		return
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Content-Disposition", fmt.Sprintf(`attachment; filename="clip-%d.srdm"`, id))
	w.Header().Set("Content-Length", strconv.Itoa(len(demo)))
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(demo)
}

// apiClipVoice is GET /api/clips/{id}/voice: the raw PCM WAV voice track as an attachment,
// or 404 when the clip has no voice.
func (s *Server) apiClipVoice(w http.ResponseWriter, r *http.Request) {
	id, ok := clipIDFromRequest(r)
	if !ok {
		writeError(w, http.StatusNotFound, "no such clip")
		return
	}
	voice, err := s.store.ClipVoice(r.Context(), id)
	if errors.Is(err, store.ErrNotFound) {
		writeError(w, http.StatusNotFound, "no such clip or no voice track")
		return
	}
	if err != nil {
		s.log.Error("clip voice download", "err", err)
		writeError(w, http.StatusInternalServerError, "could not read the clip")
		return
	}
	w.Header().Set("Content-Type", "audio/wav")
	w.Header().Set("Content-Disposition", fmt.Sprintf(`attachment; filename="clip-%d.wav"`, id))
	w.Header().Set("Content-Length", strconv.Itoa(len(voice)))
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(voice)
}

// apiClipVideo is GET /api/clips/{id}/video: the transcoded H.264/AAC MP4, served inline
// for the website's HTML5 player. http.ServeContent handles Range requests (206 partial
// content) so the player can seek while it streams. It returns 404 when the clip is gone
// or has no web video (old clips and clips whose transcode failed).
func (s *Server) apiClipVideo(w http.ResponseWriter, r *http.Request) {
	id, ok := clipIDFromRequest(r)
	if !ok {
		writeError(w, http.StatusNotFound, "no such clip")
		return
	}
	video, err := s.store.ClipVideo(r.Context(), id)
	if errors.Is(err, store.ErrNotFound) {
		writeError(w, http.StatusNotFound, "no such clip or no video")
		return
	}
	if err != nil {
		s.log.Error("clip video download", "err", err)
		writeError(w, http.StatusInternalServerError, "could not read the clip video")
		return
	}
	name := fmt.Sprintf("clip-%d.mp4", id)
	w.Header().Set("Content-Type", "video/mp4")
	w.Header().Set("Content-Disposition", fmt.Sprintf(`inline; filename="%s"`, name))
	w.Header().Set("Cache-Control", "no-store")
	http.ServeContent(w, r, name, time.Time{}, bytes.NewReader(video))
}

// apiClipSource is GET /api/clips/{id}/source: the original uploaded MJPEG AVI, served
// inline so the game client can download it and play the clip in a window.
// http.ServeContent handles Range requests and HEAD. Clips are immutable, so the response
// is cached for a year. It returns 404 when the clip is gone or has no source (old clips
// and clips uploaded without a video).
func (s *Server) apiClipSource(w http.ResponseWriter, r *http.Request) {
	id, ok := clipIDFromRequest(r)
	if !ok {
		writeError(w, http.StatusNotFound, "no such clip")
		return
	}
	source, err := s.store.ClipSource(r.Context(), id)
	if errors.Is(err, store.ErrNotFound) {
		writeError(w, http.StatusNotFound, "no such clip or no source video")
		return
	}
	if err != nil {
		s.log.Error("clip source download", "err", err)
		writeError(w, http.StatusInternalServerError, "could not read the clip source")
		return
	}
	name := fmt.Sprintf("clip-%d.avi", id)
	w.Header().Set("Content-Type", "video/x-msvideo")
	w.Header().Set("Content-Disposition", fmt.Sprintf(`inline; filename="%s"`, name))
	w.Header().Set("Cache-Control", clipMediaCacheControl)
	http.ServeContent(w, r, name, time.Time{}, bytes.NewReader(source))
}

// apiClipGameAudio is GET /api/clips/{id}/game: the uploaded game-sounds WAV, served
// inline beside the source AVI so the game client can play the clip's audio. Like source,
// it supports Range/HEAD and is cached as immutable. It returns 404 when the clip is gone
// or was uploaded without game audio.
func (s *Server) apiClipGameAudio(w http.ResponseWriter, r *http.Request) {
	id, ok := clipIDFromRequest(r)
	if !ok {
		writeError(w, http.StatusNotFound, "no such clip")
		return
	}
	gameAudio, err := s.store.ClipGameAudio(r.Context(), id)
	if errors.Is(err, store.ErrNotFound) {
		writeError(w, http.StatusNotFound, "no such clip or no game audio")
		return
	}
	if err != nil {
		s.log.Error("clip game audio download", "err", err)
		writeError(w, http.StatusInternalServerError, "could not read the clip game audio")
		return
	}
	name := fmt.Sprintf("clip-%d.wav", id)
	w.Header().Set("Content-Type", "audio/wav")
	w.Header().Set("Content-Disposition", fmt.Sprintf(`inline; filename="%s"`, name))
	w.Header().Set("Cache-Control", clipMediaCacheControl)
	http.ServeContent(w, r, name, time.Time{}, bytes.NewReader(gameAudio))
}

// apiClipReport is POST /api/clips/{id}/report. A signed-in bearer reports as the account;
// otherwise the report is keyed by client IP, so one reporter counts once per clip. The
// third distinct reporter removes the clip and returns removed=true. The response never
// includes the reporter key.
func (s *Server) apiClipReport(w http.ResponseWriter, r *http.Request) {
	id, ok := clipIDFromRequest(r)
	if !ok {
		writeError(w, http.StatusNotFound, "no such clip")
		return
	}
	account := s.optionalBearerAccount(r)
	_, reporter := s.clipViewerKey(r, account)
	reports, removed, err := s.store.ReportClip(r.Context(), id, reporter, time.Now().Unix())
	if errors.Is(err, store.ErrNotFound) {
		writeError(w, http.StatusNotFound, "no such clip")
		return
	}
	if err != nil {
		s.log.Error("report clip", "err", err)
		writeError(w, http.StatusInternalServerError, "could not report the clip")
		return
	}
	writeJSON(w, http.StatusOK, clipReportResponse{Reports: reports, Removed: removed})
}

// apiClipDelete is DELETE /api/clips/{id}: only the bearer account that uploaded the clip
// may delete it. The owner gets 204, anyone else 403, and a missing clip 404.
func (s *Server) apiClipDelete(w http.ResponseWriter, r *http.Request) {
	account, err := s.bearerAccount(r)
	if err != nil {
		writeError(w, http.StatusUnauthorized, "sign in first")
		return
	}
	id, ok := clipIDFromRequest(r)
	if !ok {
		writeError(w, http.StatusNotFound, "no such clip")
		return
	}
	err = s.store.DeleteClip(r.Context(), id, account.ID)
	if errors.Is(err, store.ErrNotFound) {
		writeError(w, http.StatusNotFound, "no such clip")
		return
	}
	if errors.Is(err, store.ErrNotClipOwner) {
		writeError(w, http.StatusForbidden, "you can only delete your own clips")
		return
	}
	if err != nil {
		s.log.Error("delete clip", "err", err)
		writeError(w, http.StatusInternalServerError, "could not delete the clip")
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// pageClips is GET /clips: the public clips page. Guests can browse and download; signing
// in with the website session adds the owner's delete forms and upload count.
func (s *Server) pageClips(w http.ResponseWriter, r *http.Request) {
	ctx := r.Context()
	account := s.webAccount(r)
	viewerID, reporter := s.clipViewerKey(r, account)
	now := time.Now().Unix()
	clips, err := s.store.Clips(ctx, store.MaxClipLimit, viewerID, reporter)
	if err != nil {
		s.log.Error("clips page list", "err", err)
		http.Error(w, "could not read the clips", http.StatusInternalServerError)
		return
	}
	featured, week, err := s.store.ClipOfTheWeek(ctx, now, viewerID, reporter)
	if err != nil {
		s.log.Error("clips page featured", "err", err)
		featured = nil
		week = store.ISOWeek(now)
	}
	uploaded := 0
	if account != nil {
		uploaded, err = s.store.CountClipsByAccount(ctx, account.ID)
		if err != nil {
			s.log.Error("clips page uploaded count", "err", err)
			uploaded = 0
		}
	}
	s.render(w, r, "clips", http.StatusOK, clipsPageData{
		Base:         s.baseFor(w, r, "Clips — Soldat Reloaded", "Community clips from Soldat Reloaded: the clip of the week plus player recordings with web video, demos and match voice to download."),
		Clips:        clips,
		Featured:     featuredClipView{Clip: featured, Week: week},
		MaxPerPlayer: store.MaxClipsPerAccount,
		Uploaded:     uploaded,
		Notice:       truncate(r.URL.Query().Get("notice"), 300),
		Error:        truncate(r.URL.Query().Get("error"), 300),
	})
}

// clipsReportPost is the website's POST /clips/{id}/report form action. Guests may report
// too; the CSRF token is required, and the reporter is the session account or the client
// IP, exactly like the API.
func (s *Server) clipsReportPost(w http.ResponseWriter, r *http.Request) {
	if !s.validCSRF(r) {
		http.Error(w, "That form expired. Go back and try again.", http.StatusBadRequest)
		return
	}
	id, ok := clipIDFromRequest(r)
	if !ok {
		redirectWithMessage(w, r, "/clips", "", "That clip no longer exists.")
		return
	}
	_, reporter := s.clipViewerKey(r, s.webAccount(r))
	_, removed, err := s.store.ReportClip(r.Context(), id, reporter, time.Now().Unix())
	if errors.Is(err, store.ErrNotFound) {
		redirectWithMessage(w, r, "/clips", "", "That clip no longer exists.")
		return
	}
	if err != nil {
		s.log.Error("report clip (website)", "err", err)
		redirectWithMessage(w, r, "/clips", "", "Could not report the clip right now. Try again.")
		return
	}
	if removed {
		redirectWithMessage(w, r, "/clips", "Thanks for reporting. The clip was removed after reaching three reports.", "")
		return
	}
	redirectWithMessage(w, r, "/clips", "Thanks for reporting. A moderator will take a look.", "")
}

// clipsDeletePost is the website's POST /clips/{id}/delete form action. It needs the
// signed-in session cookie, a valid CSRF token and ownership of the clip, then redirects
// back to /clips with a notice or an error.
func (s *Server) clipsDeletePost(w http.ResponseWriter, r *http.Request) {
	account, ok := s.webAccountOrLogin(w, r, "/clips")
	if !ok {
		return
	}
	if !s.validCSRF(r) {
		http.Error(w, "That form expired. Go back and try again.", http.StatusBadRequest)
		return
	}
	id, ok := clipIDFromRequest(r)
	if !ok {
		redirectWithMessage(w, r, "/clips", "", "That clip no longer exists.")
		return
	}
	err := s.store.DeleteClip(r.Context(), id, account.ID)
	if errors.Is(err, store.ErrNotFound) {
		redirectWithMessage(w, r, "/clips", "", "That clip no longer exists.")
		return
	}
	if errors.Is(err, store.ErrNotClipOwner) {
		redirectWithMessage(w, r, "/clips", "", "You can only delete your own clips.")
		return
	}
	if err != nil {
		s.log.Error("delete clip (website)", "err", err)
		redirectWithMessage(w, r, "/clips", "", "Could not delete the clip right now. Try again.")
		return
	}
	redirectWithMessage(w, r, "/clips", "Clip deleted.", "")
}
