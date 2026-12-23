package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"hash/fnv"
	"strconv"
	"time"
)

// Community clip rules. An account may hold at most MaxClipsPerAccount clips at once, and
// a clip is removed automatically once ClipReportThreshold distinct reporters flag it.
const (
	// MaxClipsPerAccount is one: source video and game audio make each clip large, so a
	// player keeps a single clip at a time. Accounts that already hold more keep their
	// clips, but no new upload is accepted until they delete some.
	MaxClipsPerAccount  = 1
	ClipReportThreshold = 3

	// DefaultClipLimit and MaxClipLimit bound the number of clips a list request returns.
	DefaultClipLimit = 50
	MaxClipLimit     = 200
)

var (
	// ErrClipLimit is returned when an account already holds the maximum number of clips.
	ErrClipLimit = errors.New("clip limit reached: an account may have at most 1 clip")
	// ErrNotClipOwner is returned when someone other than the author tries to delete a clip.
	ErrNotClipOwner = errors.New("only the clip's author can delete it")
	// ErrClipDemoEmpty is returned when a clip is uploaded without demo data.
	ErrClipDemoEmpty = errors.New("a clip needs demo data")
	// ErrClipReporter is returned when a report does not say who is reporting.
	ErrClipReporter = errors.New("a reporter is required")
)

// Clip is one uploaded recording and the metadata the website and the game client list.
// Demo, voice, web video (MP4), uploaded source (MJPEG AVI) and game-audio (WAV) bytes are
// never loaded for listings; only their sizes are. Mine and Reported are filled for the
// viewer of a query, not stored in the clips row. HasVideo is true once a transcoded MP4
// is stored in the video column; HasSource and HasGameAudio are true when the original
// AVI and the game-sounds WAV were uploaded. Older clips and clips whose transcode failed
// may have none of them.
type Clip struct {
	ID              int64  `json:"id"`
	Title           string `json:"title"`
	Author          string `json:"author"`
	AccountID       int64  `json:"account_id"`
	Map             string `json:"map"`
	DurationSeconds int    `json:"duration_seconds"`
	CreatedAt       int64  `json:"created_at"`
	Week            string `json:"week"`
	DemoSize        int    `json:"demo_size"`
	VoiceSize       int    `json:"voice_size"`
	VideoSize       int    `json:"video_size"`
	SourceSize      int    `json:"source_size"`
	GameAudioSize   int    `json:"game_audio_size"`
	HasVoice        bool   `json:"has_voice"`
	HasVideo        bool   `json:"has_video"`
	HasSource       bool   `json:"has_source"`
	HasGameAudio    bool   `json:"has_game_audio"`
	Mine            bool   `json:"mine"`
	Reported        bool   `json:"reported"`
}

// clipColumns is the SELECT list every clip query shares. The single placeholder is the
// reporter key used to fill Reported; queries must pass it before any other arguments.
const clipColumns = `c.id, c.title, c.username, c.account_id, c.map_name, c.duration_seconds,
	c.created_at, c.week, length(c.demo), COALESCE(length(c.voice), 0), COALESCE(length(c.video), 0),
	COALESCE(length(c.source), 0), COALESCE(length(c.game_audio), 0),
	EXISTS(SELECT 1 FROM clip_reports r WHERE r.clip_id = c.id AND r.reporter = ?)`

// ClipReporterAccount is the opaque reporter key for a signed-in account. Keys are never
// shown to other players; they only enforce one report per account per clip.
func ClipReporterAccount(accountID int64) string {
	return "account:" + strconv.FormatInt(accountID, 10)
}

// ClipReporterIP is the opaque reporter key for a signed-out visitor.
func ClipReporterIP(ip string) string { return "ip:" + ip }

// ISOWeek formats the UTC ISO week of ts as "YYYY-Www" (weeks start on Monday).
func ISOWeek(ts int64) string {
	year, week := time.Unix(ts, 0).UTC().ISOWeek()
	return fmt.Sprintf("%04d-W%02d", year, week)
}

// isoWeekBounds returns the Unix seconds of the Monday 00:00 UTC that starts the ISO week
// containing ts, and of the following Monday.
func isoWeekBounds(ts int64) (start, end int64) {
	t := time.Unix(ts, 0).UTC()
	day := time.Date(t.Year(), t.Month(), t.Day(), 0, 0, 0, 0, time.UTC)
	offset := (int(day.Weekday()) + 6) % 7 // Monday is 0
	start = day.AddDate(0, 0, -offset).Unix()
	return start, start + 7*24*60*60
}

// clipOfTheWeekScore is the stable FNV-1a hash of "<week>:<clip id>" that picks the clip of
// the week. The clip with the smallest score wins, so the choice is deterministic for a
// given week and set of clips.
func clipOfTheWeekScore(week string, id int64) uint64 {
	h := fnv.New64a()
	_, _ = h.Write([]byte(week + ":" + strconv.FormatInt(id, 10)))
	return h.Sum64()
}

// NormalizeClipLimit clamps a requested page size to 1..MaxClipLimit, using
// DefaultClipLimit for non-positive values.
func NormalizeClipLimit(limit int) int {
	if limit <= 0 {
		return DefaultClipLimit
	}
	if limit > MaxClipLimit {
		return MaxClipLimit
	}
	return limit
}

func scanClip(row interface{ Scan(...any) error }, viewerAccountID int64) (Clip, error) {
	var c Clip
	var demoSize, voiceSize, videoSize, sourceSize, gameAudioSize int64
	var reported int
	if err := row.Scan(&c.ID, &c.Title, &c.Author, &c.AccountID, &c.Map, &c.DurationSeconds,
		&c.CreatedAt, &c.Week, &demoSize, &voiceSize, &videoSize, &sourceSize, &gameAudioSize, &reported); err != nil {
		return Clip{}, err
	}
	c.DemoSize = int(demoSize)
	c.VoiceSize = int(voiceSize)
	c.VideoSize = int(videoSize)
	c.SourceSize = int(sourceSize)
	c.GameAudioSize = int(gameAudioSize)
	c.HasVoice = voiceSize > 0
	c.HasVideo = videoSize > 0
	c.HasSource = sourceSize > 0
	c.HasGameAudio = gameAudioSize > 0
	c.Mine = viewerAccountID > 0 && c.AccountID == viewerAccountID
	c.Reported = reported != 0
	return c, nil
}

func (s *Store) clipByID(ctx context.Context, id, viewerAccountID int64, reporter string) (Clip, error) {
	row := s.db.QueryRowContext(ctx, `SELECT `+clipColumns+` FROM clips c WHERE c.id = ?`, reporter, id)
	c, err := scanClip(row, viewerAccountID)
	if errors.Is(err, sql.ErrNoRows) {
		return Clip{}, ErrNotFound
	}
	if err != nil {
		return Clip{}, err
	}
	return c, nil
}

// ClipByID returns a clip's metadata without demo or voice bytes. It returns ErrNotFound
// when the clip does not exist (or was deleted).
func (s *Store) ClipByID(ctx context.Context, id int64) (Clip, error) {
	return s.clipByID(ctx, id, 0, "")
}

// ClipWithViewer returns a clip's metadata and fills Mine and Reported for the viewer.
func (s *Store) ClipWithViewer(ctx context.Context, id, viewerAccountID int64, reporter string) (Clip, error) {
	return s.clipByID(ctx, id, viewerAccountID, reporter)
}

// CountClipsByAccount is how many clips the account currently holds; the upload limit
// compares it with MaxClipsPerAccount.
func (s *Store) CountClipsByAccount(ctx context.Context, accountID int64) (int, error) {
	var count int
	err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM clips WHERE account_id = ?`, accountID).Scan(&count)
	return count, err
}

// CreateClip stores a new clip for accountID and returns it with Mine set. The per-account
// limit is enforced inside the INSERT itself, so concurrent uploads cannot exceed it;
// ErrClipLimit is returned when the account already holds MaxClipsPerAccount clips. The
// caller validates title, map and duration; the demo must be non-empty. voice, video,
// source and gameAudio may be nil: voice is the raw WAV, video is the web-playable MP4,
// source is the original uploaded MJPEG AVI and gameAudio is the game-sounds WAV. source
// and gameAudio are stored as uploaded, so they survive a failed MP4 transcode and the game
// client can still replay the clip. week is derived from now in UTC.
func (s *Store) CreateClip(ctx context.Context, accountID int64, username, title, mapName string, durationSeconds int, demo, voice, video, source, gameAudio []byte, now int64) (Clip, error) {
	if len(demo) == 0 {
		return Clip{}, ErrClipDemoEmpty
	}
	// A nil []byte would bind as an empty blob with some drivers; pass an untyped nil so an
	// absent payload is stored as NULL and the Has* flags derive from the stored length.
	var voiceArg, videoArg, sourceArg, gameAudioArg any
	if len(voice) > 0 {
		voiceArg = voice
	}
	if len(video) > 0 {
		videoArg = video
	}
	if len(source) > 0 {
		sourceArg = source
	}
	if len(gameAudio) > 0 {
		gameAudioArg = gameAudio
	}
	week := ISOWeek(now)
	res, err := s.db.ExecContext(ctx, `
		INSERT INTO clips (account_id, username, title, map_name, duration_seconds, demo, voice, video, source, game_audio, created_at, week)
		SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?
		WHERE (SELECT COUNT(*) FROM clips WHERE account_id = ?) < ?`,
		accountID, username, title, mapName, durationSeconds, demo, voiceArg, videoArg, sourceArg, gameAudioArg, now, week,
		accountID, MaxClipsPerAccount)
	if err != nil {
		return Clip{}, err
	}
	affected, err := res.RowsAffected()
	if err != nil {
		return Clip{}, err
	}
	if affected == 0 {
		return Clip{}, ErrClipLimit
	}
	id, err := res.LastInsertId()
	if err != nil {
		return Clip{}, err
	}
	return s.clipByID(ctx, id, accountID, "")
}

// Clips lists clips newest first (created_at descending, then id descending). Mine and
// Reported are filled for viewerAccountID and reporter. limit is clamped by
// NormalizeClipLimit.
func (s *Store) Clips(ctx context.Context, limit int, viewerAccountID int64, reporter string) ([]Clip, error) {
	limit = NormalizeClipLimit(limit)
	rows, err := s.db.QueryContext(ctx, `
		SELECT `+clipColumns+`
		FROM clips c
		ORDER BY c.created_at DESC, c.id DESC
		LIMIT ?`, reporter, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]Clip, 0)
	for rows.Next() {
		c, err := scanClip(rows, viewerAccountID)
		if err != nil {
			return nil, err
		}
		out = append(out, c)
	}
	return out, rows.Err()
}

// ClipDemo returns the raw demo bytes of a clip, or ErrNotFound when the clip is gone.
func (s *Store) ClipDemo(ctx context.Context, id int64) ([]byte, error) {
	var demo []byte
	err := s.db.QueryRowContext(ctx, `SELECT demo FROM clips WHERE id = ?`, id).Scan(&demo)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrNotFound
	}
	if err != nil {
		return nil, err
	}
	if len(demo) == 0 {
		return nil, ErrNotFound
	}
	return demo, nil
}

// ClipVoice returns the raw voice (PCM WAV) bytes of a clip. It returns ErrNotFound when
// the clip is gone or has no voice track.
func (s *Store) ClipVoice(ctx context.Context, id int64) ([]byte, error) {
	var voice []byte
	err := s.db.QueryRowContext(ctx, `SELECT voice FROM clips WHERE id = ?`, id).Scan(&voice)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrNotFound
	}
	if err != nil {
		return nil, err
	}
	if len(voice) == 0 {
		return nil, ErrNotFound
	}
	return voice, nil
}

// ClipVideo returns the raw web-playable MP4 bytes stored for a clip. It returns ErrNotFound
// when the clip is gone or has no video (old clips and clips whose transcode failed).
func (s *Store) ClipVideo(ctx context.Context, id int64) ([]byte, error) {
	var video []byte
	err := s.db.QueryRowContext(ctx, `SELECT video FROM clips WHERE id = ?`, id).Scan(&video)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrNotFound
	}
	if err != nil {
		return nil, err
	}
	if len(video) == 0 {
		return nil, ErrNotFound
	}
	return video, nil
}

// ClipSource returns the original uploaded MJPEG AVI bytes stored for a clip. It returns
// ErrNotFound when the clip is gone or has no source video (old clips and clips uploaded
// without a video).
func (s *Store) ClipSource(ctx context.Context, id int64) ([]byte, error) {
	var source []byte
	err := s.db.QueryRowContext(ctx, `SELECT source FROM clips WHERE id = ?`, id).Scan(&source)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrNotFound
	}
	if err != nil {
		return nil, err
	}
	if len(source) == 0 {
		return nil, ErrNotFound
	}
	return source, nil
}

// ClipGameAudio returns the uploaded game-sounds WAV (48 kHz stereo) stored for a clip. It
// returns ErrNotFound when the clip is gone or was uploaded without game audio.
func (s *Store) ClipGameAudio(ctx context.Context, id int64) ([]byte, error) {
	var gameAudio []byte
	err := s.db.QueryRowContext(ctx, `SELECT game_audio FROM clips WHERE id = ?`, id).Scan(&gameAudio)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrNotFound
	}
	if err != nil {
		return nil, err
	}
	if len(gameAudio) == 0 {
		return nil, ErrNotFound
	}
	return gameAudio, nil
}

// DeleteClip removes a clip when accountID is its author. It returns ErrNotFound when the
// clip does not exist and ErrNotClipOwner when it belongs to someone else. The reports are
// removed with the clip by the foreign key.
func (s *Store) DeleteClip(ctx context.Context, id, accountID int64) error {
	res, err := s.db.ExecContext(ctx, `DELETE FROM clips WHERE id = ? AND account_id = ?`, id, accountID)
	if err != nil {
		return err
	}
	affected, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if affected > 0 {
		return nil
	}
	var owner int64
	err = s.db.QueryRowContext(ctx, `SELECT account_id FROM clips WHERE id = ?`, id).Scan(&owner)
	if errors.Is(err, sql.ErrNoRows) {
		return ErrNotFound
	}
	if err != nil {
		return err
	}
	return ErrNotClipOwner
}

// ReportClip records one report from reporter (see ClipReporterAccount and ClipReporterIP).
// A reporter counts once per clip; the clip stays until ClipReportThreshold distinct
// reporters have flagged it, at which point the clip row (and its reports) is deleted and
// removed is true. reports is the number of distinct reporters at the end. It returns
// ErrNotFound when the clip does not exist. The reporter key is never exposed.
func (s *Store) ReportClip(ctx context.Context, id int64, reporter string, now int64) (reports int, removed bool, err error) {
	if reporter == "" {
		return 0, false, ErrClipReporter
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return 0, false, err
	}
	defer tx.Rollback()
	// The INSERT is the first statement so the transaction takes the write lock at once:
	// two concurrent reports then serialise instead of racing between a read and a write.
	if _, err := tx.ExecContext(ctx, `INSERT OR IGNORE INTO clip_reports (clip_id, reporter, created_at) VALUES (?, ?, ?)`, id, reporter, now); err != nil {
		if isForeignKeyErr(err) {
			return 0, false, ErrNotFound
		}
		return 0, false, err
	}
	// Guard the missing-clip case even if foreign keys are off on this connection.
	var exists int
	if err := tx.QueryRowContext(ctx, `SELECT COUNT(*) FROM clips WHERE id = ?`, id).Scan(&exists); err != nil {
		return 0, false, err
	}
	if exists == 0 {
		return 0, false, ErrNotFound
	}
	if err := tx.QueryRowContext(ctx, `SELECT COUNT(*) FROM clip_reports WHERE clip_id = ?`, id).Scan(&reports); err != nil {
		return 0, false, err
	}
	if reports >= ClipReportThreshold {
		if _, err := tx.ExecContext(ctx, `DELETE FROM clips WHERE id = ?`, id); err != nil {
			return 0, false, err
		}
		removed = true
	}
	if err := tx.Commit(); err != nil {
		return 0, false, err
	}
	return reports, removed, nil
}

// ClipOfTheWeek picks the current ISO week's featured clip deterministically: among clips
// created in the week, the one with the smallest FNV-1a hash of "<week>:<id>" wins. When
// no clip was created this week it falls back to the newest clip overall; when there are
// no clips at all the clip is nil. The week string is always returned. Mine and Reported
// are filled for the viewer, and deleted clips never take part.
func (s *Store) ClipOfTheWeek(ctx context.Context, now int64, viewerAccountID int64, reporter string) (*Clip, string, error) {
	week := ISOWeek(now)
	start, end := isoWeekBounds(now)
	rows, err := s.db.QueryContext(ctx, `
		SELECT `+clipColumns+`
		FROM clips c
		WHERE c.created_at >= ? AND c.created_at < ?
		ORDER BY c.id ASC`, reporter, start, end)
	if err != nil {
		return nil, week, err
	}
	var best *Clip
	var bestScore uint64
	for rows.Next() {
		c, err := scanClip(rows, viewerAccountID)
		if err != nil {
			rows.Close()
			return nil, week, err
		}
		score := clipOfTheWeekScore(week, c.ID)
		if best == nil || score < bestScore || (score == bestScore && c.ID < best.ID) {
			chosen := c
			best = &chosen
			bestScore = score
		}
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return nil, week, err
	}
	rows.Close()
	if best != nil {
		return best, week, nil
	}
	// Nothing was uploaded this week: the newest clip overall is featured instead.
	row := s.db.QueryRowContext(ctx, `
		SELECT `+clipColumns+`
		FROM clips c
		ORDER BY c.created_at DESC, c.id DESC
		LIMIT 1`, reporter)
	c, err := scanClip(row, viewerAccountID)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, week, nil
	}
	if err != nil {
		return nil, week, err
	}
	return &c, week, nil
}
