package menu

// The Clips page: the clips saved here in demos/ (the clip key's `clip_*.srdm` with the
// voice track beside them), their on-demand video render (RENDER VIDEO, or first when
// EDIT/UPLOAD needs one), their upload to the website, and the community's clips with
// the clip of the week.
//
// Playing a clip:
//   - a local clip with its .avi beside the demo, or a community clip whose source AVI
//     the website stored, opens in the windowed player overlay (menu/clip_playback.odin
//     owns the Player; this page draws and drives the overlay), using the .avi and the
//     .wav / .game.wav tracks beside it;
//   - a community clip's missing source video, game audio and voice are downloaded into
//     demos/ as community_<id>.avi / .game.wav / .wav in the background and reused from
//     there next time (never downloaded again while the file exists);
//   - an older clip with no video source, and a local clip with no .avi, keep the
//     full-screen replay through the Play_Demo request the Demos page uses; an older
//     community clip's .srdm and .wav are cached in demos/ as community_<id>.srdm /
//     .wav and reused when already there.
//
// Uploads, reports, deletes and the clip list itself go to the platform's /api/clips
// endpoints on a thread of their own, so a frame never waits on the website.
//
//   menu/clips.odin          this: the page, its state, its requests and the overlay
//   menu/clip_playback.odin  the shared windowed Player and the cached downloads
//
// The page is drawn as rows of the menu's scrolling column; one request runs at a time,
// started by opening the page or by an action, and its answer is taken in clips_update.

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:time/timezone"

import rl "vendor:raylib"

import "../../../core/http"
import sim "../../../core/game"
import res "../../../core/resources"
import "../../../core/utils"
import "../demo"
import "../ui"

CLIPS_LIMIT :: 50
CLIPS_PER_PLAYER :: 1 // the platform's maximum, if the API doesn't say
CLIP_TITLE_MAX :: 80 // characters the website takes
CLIP_DEMO_MAX_BYTES :: 6 << 20
CLIP_VOICE_MAX_BYTES :: 8 << 20
CLIP_GAME_AUDIO_MAX_BYTES :: 10 << 20 // the platform's game WAV cap
CLIPS_VIDEO_MAX_BYTES :: 128 << 20 // the platform's decoded MJPEG AVI cap
CLIPS_MP4_MAX_BYTES :: 32 << 20 // the client-encoded MP4's cap in an upload
CLIPS_REQUEST_MAX_BYTES :: 256 << 20 // the platform's whole JSON request cap
CLIPS_WEEK_MAX :: 16
LCLIP_ROW_H :: 44
CLIP_CARD_H :: 96

// The clip lengths offered, in seconds; 0 keeps no clips. A config's own between them
// stays until one is picked.
@(rodata)
CLIP_CHOICES := [?]i32{0, 15, 30, 60, 120}
@(rodata)
CLIP_CHOICE_NAMES := [?]string{"Off", "15s", "30s", "1m", "2m"}
// The clip video render presets, in res.Clip_Video_Quality's order without the old Off
// (configs carrying it are read as Medium).
@(private = "file", rodata)
CLIP_VIDEO_NAMES := [5]string{
	"Low (480 px, 15 fps)",
	"Medium (720 px, 20 fps)",
	"High (960 px, 30 fps)",
	"Very high (1280 px, 30 fps)",
	"Ultra (1920 px, 30 fps)",
}

Clips_Status :: enum {
	Idle,
	Loading,
	Ready,
	Failed,
}

Clips_Busy :: enum {
	None,
	Refresh,
	Upload,
	Download,
	Report,
	Delete,
}

Clips_Action :: enum {
	None,
	Play,
	Report,
	Delete,
}

// One community clip, as the API describes it and the page shows it.
Clips_Info :: struct {
	id:               i64,
	account_id:       i64,
	title:            utils.Short_String(240),
	author:           utils.Short_String(64),
	map_name:         utils.Short_String(64),
	duration_seconds: i32,
	created_at:       i64,
	week:             utils.Short_String(CLIPS_WEEK_MAX),
	demo_size:        i64,
	voice_size:       i64,
	video_size:       i64,
	source_size:      i64,
	game_audio_size:  i64,
	has_voice:        bool,
	has_video:        bool, // the website's MP4 (encoded by the client)
	has_source:       bool, // the original MJPEG AVI the in-game player plays
	has_game_audio:   bool, // the game-sounds WAV the in-game player mixes under the voice
	mine:             bool,
	reported:         bool,
}

// One clip saved in demos/: its listing, and whether its voice track, video and game
// audio are beside it.
Clips_Local :: struct {
	listing:        demo.Listing,
	has_voice:      bool,
	has_video:      bool,
	has_mp4:        bool,
	has_game_audio: bool,
	edited:         bool, // cut by the editor: upload starts video and audio together
	edited_seconds: i32, // the cut video's length, as its .edit marker records it
}

// What a click on a PLAY button asks for, taken by the next clips_update (the page acts
// during the draw pass, and opening the Player has to be on the update side).
Clips_Play_Kind :: enum {
	None,
	Community,
	Local,
}

Clips_Play_Request :: struct {
	kind:        Clips_Play_Kind,
	clip:        Clips_Info, // the community clip to play
	local_name:  utils.Short_String(96),
	local_title: utils.Short_String(240),
	local_meta:  utils.Short_String(240),
}

// Which way a clip is played: in the windowed overlay when it has a video source (a
// community clip's has_source, or a local clip's .avi beside the demo), else through the
// full-screen replay of its demo.
Clips_Play_Mode :: enum {
	Replay,
	Overlay,
}

clips_play_mode :: proc(has_source: bool) -> Clips_Play_Mode {
	return .Overlay if has_source else .Replay
}

// The Clips tab's windowed player overlay: a community clip with a source video, or a
// local clip whose .avi is beside its demo. Modal over the page: the page's input is
// swallowed while it is open, and Escape or CLOSE puts it away (stopping its audio).
Clip_Overlay :: struct {
	open:        bool,
	state:       Clip_Play_State,
	is_local:    bool,
	clip_id:     i64,
	has_voice:   bool,
	has_game:    bool,
	open_failed: bool, // the AVI couldn't be opened: RETRY fetches it again (or PLAY DEMO)
	title:       utils.Short_String(240),
	meta:        utils.Short_String(240),
	name:        utils.Short_String(96), // the demo stem in demos/
	error:       utils.Short_String(240),
	warning:     utils.Short_String(160),
}

Clips_Page :: struct {
	initialized: bool, // the page's arenas and local list are set up
	arena:      virtual.Arena, // the community list, featured and week
	text_arena: virtual.Arena, // the upload title
	on_page:    bool,
	// local clips
	local_listed:         bool,
	local:                [dynamic]Clips_Local,
	selected_local:       int,
	confirm_local:        utils.Short_String(96),
	delete_local_wanted:  bool,
	delete_local_name:    utils.Short_String(96),
	title:                string,
	title_edited:         bool,
	// a status line for the actions taken on the page
	status:       utils.Short_String(200),
	status_error: bool,
	// community clips
	community_status: Clips_Status,
	community_error:  utils.Short_String(200),
	clips:            []Clips_Info,
	featured:         Clips_Info,
	featured_set:     bool,
	week:             utils.Short_String(CLIPS_WEEK_MAX),
	max_per_player:   i32,
	uploaded:         i32,
	// the one request in flight
	fetch:       ^Clips_Fetch,
	list_wanted: bool,
	busy:        Clips_Busy,
	busy_id:     i64,
	// a demo to play, handed to the client when the frame can take it
	play_wanted: bool,
	play_name:   utils.Short_String(96),
	// the boot popup's PLAY CLIP: play the featured clip as soon as the list is in
	play_featured_wanted: bool,
	// a PLAY button pressed this pass, taken at the start of the next clips_update
	play_request: Clips_Play_Request,
	// the windowed player overlay: a community clip with a source video, or a local
	// clip with its .avi
	overlay: Clip_Overlay,
	// the clip editor: a local clip's multi-segment video cut, opened by its EDIT row
	editor: Clip_Editor,
	// an EDIT button pressed this pass, taken by the next clips_update
	edit_wanted: bool,
	edit_name:   utils.Short_String(96),
	// an offline video render asked for this pass, taken by the next clips_update
	render_wanted: bool,
	render_name:   utils.Short_String(96),
	render_then:   Clip_Render_Then,
	render_force:  bool,
	// an older community clip's demo download (the full-screen replay) on its way
	demo_pending:    bool,
	demo_name:       utils.Short_String(96),
	demo_title:      utils.Short_String(240),
	demo_has_voice:  bool,
	demo_clip_id:    i64,
}

clips_page: Clips_Page

// ---------------------------------------------------------------------------------
// The platform's shapes

Clips_Wire_Clip :: struct {
	id:               i64    `json:"id"`,
	title:            string `json:"title"`,
	author:           string `json:"author"`,
	account_id:       i64    `json:"account_id"`,
	map_name:         string `json:"map"`,
	duration_seconds: i32    `json:"duration_seconds"`,
	created_at:       i64    `json:"created_at"`,
	week:             string `json:"week"`,
	demo_size:        i64    `json:"demo_size"`,
	voice_size:       i64    `json:"voice_size"`,
	video_size:       i64    `json:"video_size"`,
	source_size:      i64    `json:"source_size"`,
	game_audio_size:  i64    `json:"game_audio_size"`,
	has_voice:        bool   `json:"has_voice"`,
	has_video:        bool   `json:"has_video"`,
	has_source:       bool   `json:"has_source"`,
	has_game_audio:   bool   `json:"has_game_audio"`,
	mine:             bool   `json:"mine"`,
	reported:         bool   `json:"reported"`,
}

Clips_Wire_List :: struct {
	clips:          []Clips_Wire_Clip `json:"clips"`,
	featured:       Clips_Wire_Clip   `json:"featured"`,
	week:           string            `json:"week"`,
	max_per_player: i32               `json:"max_per_player"`,
	uploaded:       i32               `json:"uploaded"`,
}

@(private = "file")
Clips_Wire_Report :: struct {
	reports: i32  `json:"reports"`,
	removed: bool `json:"removed"`,
}

Clips_Wire_Upload :: struct {
	title:            string `json:"title"`,
	map_name:         string `json:"map"`,
	duration_seconds: i32    `json:"duration_seconds"`,
	demo_base64:      string `json:"demo_base64"`,
	voice_base64:     string `json:"voice_base64,omitempty"`,
}

// The upload body for a clip with a video: the video fields always go together, and
// video_start_ms is sent even when 0.
Clips_Wire_Upload_Video :: struct {
	title:            string `json:"title"`,
	map_name:         string `json:"map"`,
	duration_seconds: i32    `json:"duration_seconds"`,
	demo_base64:      string `json:"demo_base64"`,
	voice_base64:     string `json:"voice_base64,omitempty"`,
	video_base64:     string `json:"video_base64"`,
	mp4_base64:       string `json:"mp4_base64,omitempty"`,
	game_audio_base64: string `json:"game_audio_base64,omitempty"`,
	video_start_ms:   i32    `json:"video_start_ms"`,
}

// ---------------------------------------------------------------------------------
// One request on its thread

@(private = "file")
Clips_Fetch_Kind :: enum {
	List,
	Upload,
	Report,
	Delete,
}

@(private = "file")
Clips_Fetch :: struct {
	thread: ^thread.Thread,
	done:   bool, // atomic: the thread's work is over, and what follows may be read
	kind:   Clips_Fetch_Kind,
	// JSON requests
	method: string, // a literal, not freed
	url:    string,
	body:   string,
	token:  string,
	reply:  []u8,
	status: int,
	ok:     bool,
	// what the request was for, for its answer's message
	clip_id:       i64,
	clip_title:    utils.Short_String(240),
	clip_author:   utils.Short_String(64),
	uploaded_name: utils.Short_String(96),
}

@(private = "file")
clips_fetch_thread :: proc(data: rawptr) {
	f := (^Clips_Fetch)(data)
	#partial switch f.kind {
	case .List, .Upload, .Report, .Delete:
		f.reply, f.status, f.ok = http.request_json(f.method, f.url, f.body, f.token, AGENT, context.allocator)
	}
	sync.atomic_store(&f.done, true)
}

@(private = "file")
clips_fetch_free :: proc(f: ^Clips_Fetch) {
	if f.thread != nil {
		thread.join(f.thread)
		thread.destroy(f.thread)
	}
	if len(f.url) > 0 do delete(f.url)
	if len(f.body) > 0 do delete(f.body)
	if len(f.token) > 0 do delete(f.token)
	if len(f.reply) > 0 do delete(f.reply)
	free(f)
}

// A request ready to go, its strings its own; `body`, when not empty, is the caller's
// heap string and the request takes it (the upload's JSON is large).
@(private = "file")
clips_fetch_new :: proc(kind: Clips_Fetch_Kind, method, url, body, token: string) -> ^Clips_Fetch {
	f := new(Clips_Fetch)
	f.kind = kind
	f.method = method
	f.url = strings.clone(url)
	if body != "" do f.body = body
	f.token = strings.clone(token)
	return f
}

@(private = "file")
clips_fetch_go :: proc(c: ^Clips_Page, f: ^Clips_Fetch) -> bool {
	f.thread = thread.create_and_start_with_data(f, clips_fetch_thread)
	if f.thread == nil {
		clips_fetch_free(f)
		return false
	}
	c.fetch = f
	return true
}

// ---------------------------------------------------------------------------------
// Life and small helpers

clips_set_status :: proc(c: ^Clips_Page, text: string, is_error := false) {
	utils.short_string_set(&c.status, text)
	c.status_error = is_error
}

clips_set_error :: proc(c: ^Clips_Page, text: string) {
	clips_set_status(c, text, true)
}

@(private = "file")
clips_signed_in :: proc(menu: ^Menu) -> bool {
	return menu.config.account.token != ""
}

clips_platform_url :: proc(menu: ^Menu) -> string {
	return strings.trim_right(strings.trim_space(menu.config.network.platform), "/")
}

@(private = "file")
clips_busy :: proc(c: ^Clips_Page) -> bool {
	return c.fetch != nil || c.busy != .None
}

// Something that must not be interrupted by a local action: an upload or a community
// download/report/delete in flight. A refresh of the list alone doesn't hold local clips
// back: playing or deleting one is local, and the list can finish afterwards.
@(private = "file")
clips_local_held :: proc(c: ^Clips_Page) -> bool {
	#partial switch c.busy {
	case .Upload, .Download, .Report, .Delete: return true
	}
	return false
}

@(private = "file")
clips_truncate :: proc(text: string, max_bytes: int) -> string {
	if len(text) <= max_bytes do return text
	cut := max_bytes
	for cut > 0 && (text[cut] & 0xC0) == 0x80 do cut -= 1 // don't cut a character in two
	return text[:cut]
}

@(private = "file")
clips_limit :: proc(c: ^Clips_Page) -> i32 {
	limit := c.max_per_player
	if limit <= 0 do limit = CLIPS_PER_PLAYER
	return limit
}

// The title a clip is given before any is typed: the map and when it was recorded.
clips_default_title :: proc(l: ^demo.Listing) -> string {
	map_name := utils.short_string_text(&l.header.map_name)
	if map_name == "" do map_name = l.name
	return clips_truncate(fmt.tprintf("%s %s", map_name, l.recorded), CLIP_TITLE_MAX)
}

@(private = "file")
clips_duration_seconds :: proc(ticks: u32) -> i32 {
	seconds := i32((ticks + sim.TICK_RATE / 2) / sim.TICK_RATE)
	return clamp(seconds, 1, 120)
}

@(private = "file")
clips_duration_text :: proc(seconds: i32) -> string {
	s := max(seconds, 0)
	return fmt.tprintf("%d:%02d", s / 60, s % 60)
}

@(private = "file")
clips_read_u32 :: proc(at: []u8) -> u32 {
	return u32(at[0]) | u32(at[1]) << 8 | u32(at[2]) << 16 | u32(at[3]) << 24
}

// `id` inside the RIFF chunk from `start` to `end`, looking into LISTs; its body and
// size when found.
@(private = "file")
clips_riff_find :: proc(data: []u8, id: string, start, end: int) -> (body, size: int, found: bool) {
	at := start
	for at + 8 <= end {
		chunk_id := string(data[at:at + 4])
		n := int(clips_read_u32(data[at + 4:]))
		b := at + 8
		if b > end do break
		avail := min(n, end - b)
		if chunk_id == id do return b, avail, true
		if chunk_id == "LIST" && avail >= 4 {
			if rb, rs, rok := clips_riff_find(data, id, b + 4, b + avail); rok do return rb, rs, true
		}
		next := b + n + (n & 1)
		if next <= at do break
		at = next
	}
	return 0, 0, false
}

// The frame count and frame rate (dwRate / dwScale) a clip's MJPEG AVI records in its
// stream header. False if it isn't a RIFF/AVI with a video stream header.
clips_avi_info :: proc(data: []u8) -> (frames, rate, scale: int, ok: bool) {
	if len(data) < 12 || string(data[:4]) != "RIFF" || string(data[8:12]) != "AVI " do return
	body, size, found := clips_riff_find(data, "strh", 12, len(data))
	if !found || size < 36 do return
	scale = int(clips_read_u32(data[body + 20:]))
	rate = int(clips_read_u32(data[body + 24:]))
	frames = int(clips_read_u32(data[body + 32:]))
	if frames <= 0 || rate <= 0 || scale <= 0 do return 0, max(rate, 0), max(scale, 0), false
	return frames, rate, scale, true
}

// The whole seconds a clip's video runs (frames at `rate`/`scale` a second), rounded to
// the nearest second and at least 1; used as an edited clip's upload duration.
clips_video_seconds :: proc(frames, rate, scale: int) -> i32 {
	if frames <= 0 || rate <= 0 || scale <= 0 do return 0
	seconds := i32((i64(frames) * i64(scale) * 2 + i64(rate)) / (2 * i64(rate)))
	if seconds < 1 do seconds = 1
	return seconds
}

// Where a clip's video starts, in milliseconds from its demo segment's start: the
// demo's length less the AVI's own length (its frames at `rate`/`scale` a second), on
// the client's tick clock. 0 for a clip no longer than its video; clamped to the
// platform's 0..120000 range.
clips_video_start_ms :: proc(demo_ticks: u32, frames, rate, scale: int) -> i32 {
	if demo_ticks == 0 || frames <= 0 || rate <= 0 || scale <= 0 do return 0
	video_ticks := i64(frames) * i64(sim.TICK_RATE) * i64(scale) / i64(rate)
	offset := i64(demo_ticks) - video_ticks
	if offset < 0 do offset = 0
	ms := offset * 1000 / i64(sim.TICK_RATE)
	if ms > 120000 do ms = 120000
	return i32(ms)
}

@(private = "file")
clips_date_text :: proc(unix: i64) -> string {
	local, _ := timezone.region_load("local", context.temp_allocator)
	at, ok := time.time_to_datetime(time.unix(unix, 0))
	if !ok do return "-"
	if local != nil {
		if shifted, shifted_ok := timezone.datetime_to_tz(at, local); shifted_ok do at = shifted
	}
	return fmt.tprintf("%04d-%02d-%02d %02d:%02d", at.year, at.month, at.day, at.hour, at.minute)
}

@(private = "file")
clips_reply_error :: proc(reply: []u8, status: int) -> string {
	if status == 0 do return "The Soldat Reloaded website can't be reached right now."
	api_error: Api_Error
	if len(reply) > 0 && json.unmarshal(reply, &api_error, allocator = context.temp_allocator) == nil && api_error.error != "" do return api_error.error
	return fmt.tprintf("The website answered %d. Try again.", status)
}

clips_info_from_wire :: proc(info: ^Clips_Info, wire: Clips_Wire_Clip) {
	info^ = {
		id               = wire.id,
		account_id       = wire.account_id,
		duration_seconds = wire.duration_seconds,
		created_at       = wire.created_at,
		demo_size        = wire.demo_size,
		voice_size       = wire.voice_size,
		video_size       = wire.video_size,
		source_size      = wire.source_size,
		game_audio_size  = wire.game_audio_size,
		has_voice        = wire.has_voice,
		has_video        = wire.has_video,
		has_source       = wire.has_source,
		has_game_audio   = wire.has_game_audio,
		mine             = wire.mine,
		reported         = wire.reported,
	}
	utils.short_string_set(&info.title, wire.title)
	utils.short_string_set(&info.author, wire.author)
	utils.short_string_set(&info.map_name, wire.map_name)
	utils.short_string_set(&info.week, wire.week)
}

// What a clip's media adds up to, as the rows show it: "voice · video · game audio" for
// whichever it has, "" for none. The video is the original MJPEG AVI the in-game player
// plays (a local clip's .avi, or a community clip's has_source).
clips_media_text :: proc(has_voice, has_video, has_game_audio: bool) -> string {
	b := strings.builder_make(context.temp_allocator)
	if has_voice do strings.write_string(&b, "voice")
	if has_video {
		if strings.builder_len(b) > 0 do strings.write_string(&b, " · ")
		strings.write_string(&b, "video")
	}
	if has_game_audio {
		if strings.builder_len(b) > 0 do strings.write_string(&b, " · ")
		strings.write_string(&b, "game audio")
	}
	return strings.to_string(b)
}

// ---------------------------------------------------------------------------------
// Local clips

@(private = "file")
clips_local_clear :: proc(c: ^Clips_Page) {
	for &lc in c.local {
		delete(lc.listing.name)
		delete(lc.listing.recorded)
	}
	clear(&c.local)
}

clips_local_find :: proc(c: ^Clips_Page, name: string) -> int {
	for &lc, i in c.local {
		if lc.listing.name == name do return i
	}
	return -1
}

@(private = "file")
clips_set_title :: proc(c: ^Clips_Page, text: string) {
	c.title = strings.clone(text, virtual.arena_allocator(&c.text_arena))
}

// Pick a local clip: the upload title follows it with its default until it is edited.
clips_select_local :: proc(k: ^ui.Kit, c: ^Clips_Page, index: int) {
	if index < 0 || index >= len(c.local) do return
	c.selected_local = index
	c.title_edited = false
	c.confirm_local = {}
	clips_set_title(c, clips_default_title(&c.local[index].listing))
	if k != nil do ui.edit_stop(k) // a title being typed makes way for the new default
}

// The seconds an edited clip's .edit marker records (the editor writes the cut video's
// rounded length there); 0 when the marker is absent or unreadable.
clips_edit_marker_seconds :: proc(name: string) -> i32 {
	data, err := os.read_entire_file(demo.edit_path(name), context.temp_allocator)
	if err != nil || len(data) == 0 do return 0
	seconds, ok := strconv.parse_int(strings.trim_space(string(data)))
	if !ok || seconds <= 0 do return 0
	return i32(seconds)
}

// The clips saved in demos/: `clip_*.srdm` only, newest first, with whether each has
// its WAV voice track and its AVI video beside it.
clips_local_reload :: proc(k: ^ui.Kit, c: ^Clips_Page) {
	previous := c.selected_local
	previous_name := ""
	if previous >= 0 && previous < len(c.local) do previous_name = strings.clone(c.local[previous].listing.name, context.temp_allocator)
	clips_local_clear(c)
	all := demo.demo_list()
	for l in all {
		lower := strings.to_lower(l.name, context.temp_allocator)
		if !strings.has_prefix(lower, "clip_") {
			delete(l.name)
			delete(l.recorded)
			continue
		}
		append(&c.local, Clips_Local{
			listing        = l,
			has_voice      = utils.file_exists(demo.wav_path(l.name)),
			has_video      = utils.file_exists(demo.avi_path(l.name)),
			has_mp4        = utils.file_exists(demo.mp4_path(l.name)),
			has_game_audio = utils.file_exists(demo.game_audio_path(l.name)),
			edited         = utils.file_exists(demo.edit_path(l.name)),
			edited_seconds = clips_edit_marker_seconds(l.name) if utils.file_exists(demo.edit_path(l.name)) else 0,
		})
	}
	delete(all)
	// keep the same clip picked when it is still there, else the first (or none)
	matched := -1
	if previous_name != "" do matched = clips_local_find(c, previous_name)
	at := matched
	if at < 0 && len(c.local) > 0 do at = 0
	if at < 0 {
		c.selected_local = -1
		c.confirm_local = {}
		return
	}
	if matched >= 0 {
		c.selected_local = at
		if !c.title_edited || c.title == "" do clips_select_local(k, c, at)
	} else {
		clips_select_local(k, c, at)
	}
	// a pending delete for a clip that is gone makes no sense
	if confirm := utils.short_string_text(&c.confirm_local); confirm != "" && clips_local_find(c, confirm) < 0 {
		c.confirm_local = {}
	}
}

// Ask the client to render `name`'s video offline; the Clips page's next update hands
// Render_Clip to main, and clips_render_finished carries out `then` when it succeeds.
clips_request_render :: proc(c: ^Clips_Page, name: string, then: Clip_Render_Then, force := false) {
	utils.short_string_set(&c.render_name, name)
	c.render_then = then
	c.render_force = force
	c.render_wanted = true
	switch then {
	case .None:   clips_set_status(c, fmt.tprintf("Rendering video for \"%s\"...", name), false)
	case .Edit:   clips_set_status(c, "Rendering the clip's video before opening it...", false)
	case .Upload: clips_set_status(c, "Rendering the clip's video before upload...", false)
	}
}

// A render asked for from the page is over: success (show it, open the editor, or start
// the upload), failure (leave the list refreshed and explain), or cancel.
clips_render_finished :: proc(menu: ^Menu, name: string, then: Clip_Render_Then, ok: bool, message: string, cancelled: bool) {
	c := &clips_page
	if !c.initialized do return
	c.render_wanted = false
	// the rendered AVI/MP4 are now beside the demo; refresh what the rows know
	clips_local_reload(&menu.kit, c)
	c.local_listed = true
	index := clips_local_find(c, name)
	if index >= 0 {
		c.selected_local = index
		if !c.title_edited || c.title == "" do clips_select_local(&menu.kit, c, index)
	}
	if !ok {
		if cancelled {
			clips_set_status(c, "Render cancelled.", false)
		} else if message != "" {
			clips_set_error(c, message)
		} else {
			clips_set_error(c, "The clip's video couldn't be rendered.")
		}
		return
	}
	switch then {
	case .None:
		title := name
		if index >= 0 && c.title != "" do title = c.title
		clips_set_status(c, fmt.tprintf("Rendered video for \"%s\".", title), false)
	case .Edit:
		clips_editor_open(menu, c, name)
	case .Upload:
		clips_start_upload(menu, c)
	}
}

// The local clip's files gone: its demo, its voice track and its video, if any.
@(private = "file")
clips_delete_local_files :: proc(name: string) -> bool {
	ok := true
	if err := os.remove(demo.demo_path(name)); err != nil do ok = false
	_ = os.remove(demo.wav_path(name))
	_ = os.remove(demo.avi_path(name))
	_ = os.remove(demo.mp4_path(name))
	_ = os.remove(demo.game_audio_path(name))
	_ = os.remove(demo.edit_path(name))
	_ = os.remove(demo.clip_meta_path(name))
	return ok
}

@(private = "file")
clips_do_local_delete :: proc(k: ^ui.Kit, c: ^Clips_Page) {
	name := strings.clone(utils.short_string_text(&c.delete_local_name), context.temp_allocator)
	c.delete_local_wanted = false
	c.confirm_local = {}
	if name == "" do return
	if clips_delete_local_files(name) {
		clips_set_status(c, fmt.tprintf("Deleted local clip %s.", name), false)
	} else {
		clips_set_error(c, fmt.tprintf("Could not delete the local clip %s.", name))
	}
	clips_local_reload(k, c)
}

// ---------------------------------------------------------------------------------
// The requests

@(private = "file")
clips_start_list :: proc(menu: ^Menu, c: ^Clips_Page) {
	base := clips_platform_url(menu)
	if base == "" {
		c.community_status = .Failed
		utils.short_string_set(&c.community_error, "Set the account website on the Gather page first.")
		return
	}
	url := strings.concatenate({base, fmt.tprintf("/api/clips?limit=%d", CLIPS_LIMIT)}, context.temp_allocator)
	f := clips_fetch_new(.List, "GET", url, "", menu.config.account.token)
	if !clips_fetch_go(c, f) {
		c.community_status = .Failed
		utils.short_string_set(&c.community_error, "The client couldn't start the request for the clips.")
		return
	}
	c.community_status = .Loading
	c.busy = .Refresh
	c.busy_id = 0
}

@(private = "file")
clips_build_upload :: proc(lc: ^Clips_Local, title: string) -> (body: string, ok: bool, why: string) {
	path := demo.demo_path(lc.listing.name)
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return "", false, "That clip's demo file couldn't be read from demos/."
	defer delete(data)
	if len(data) == 0 do return "", false, "That clip's demo file is empty."
	if len(data) > CLIP_DEMO_MAX_BYTES do return "", false, fmt.tprintf("That clip is too large to upload: the demo is %d KiB, the limit is %d KiB.", len(data) / 1024, CLIP_DEMO_MAX_BYTES / 1024)
	voice_b64 := ""
	// Odin's defer runs at the end of its block, not its procedure: these two strings
	// must outlive the if blocks and the json.marshal below, so their deletes belong to
	// the procedure's scope (a block-scoped delete let the JSON builder reuse the video
	// string's memory and wrote raw bytes into the request).
	defer if len(voice_b64) > 0 do delete(voice_b64)
	if wav_data, werr := os.read_entire_file(demo.wav_path(lc.listing.name), context.allocator); werr == nil {
		defer delete(wav_data)
		if len(wav_data) > 0 {
			if len(wav_data) > CLIP_VOICE_MAX_BYTES do return "", false, fmt.tprintf("That clip's voice track is too large to upload: %d KiB, the limit is %d KiB.", len(wav_data) / 1024, CLIP_VOICE_MAX_BYTES / 1024)
			voice_b64 = base64.encode(wav_data, allocator = context.allocator)
			if voice_b64 == "" do return "", false, "The client couldn't encode the clip's voice track."
		}
	}
	// the clip's video, when it has one: the MJPEG AVI beside the demo, and where in the
	// demo it starts (0 for a clip no longer than the video, or an edited clip whose
	// video and audio were cut together)
	video_b64 := ""
	defer if len(video_b64) > 0 do delete(video_b64)
	video_start: i32 = 0
	video_seconds: i32 = 0
	if avi_data, aerr := os.read_entire_file(demo.avi_path(lc.listing.name), context.allocator); aerr == nil {
		defer delete(avi_data)
		if len(avi_data) > 0 {
			if len(avi_data) > CLIPS_VIDEO_MAX_BYTES do return "", false, fmt.tprintf("That clip's video is too large to upload: %d KiB, the limit is %d KiB.", len(avi_data) / 1024, CLIPS_VIDEO_MAX_BYTES / 1024)
			frames, rate, scale, avi_ok := clips_avi_info(avi_data)
			if !avi_ok do return "", false, "That clip's .avi video couldn't be read; the clip needs its demo and voice only, or record it again."
			video_b64 = base64.encode(avi_data, allocator = context.allocator)
			if video_b64 == "" do return "", false, "The client couldn't encode the clip's video."
			video_seconds = clips_video_seconds(frames, rate, scale)
			video_start = 0 if lc.edited else clips_video_start_ms(lc.listing.header.ticks, frames, rate, scale)
		}
	}
	// the web video the client encoded from that AVI (and the WAVs), sent beside the AVI
	// the in-game player and the editor use
	mp4_b64 := ""
	defer if len(mp4_b64) > 0 do delete(mp4_b64)
	if video_b64 != "" {
		mp4_data, merr := os.read_entire_file(demo.mp4_path(lc.listing.name), context.allocator)
		if merr != nil || len(mp4_data) == 0 {
			delete(mp4_data)
			return "", false, "That clip's web video hasn't been encoded yet. Render it on the Clips page first."
		}
		defer delete(mp4_data)
		if len(mp4_data) > CLIPS_MP4_MAX_BYTES do return "", false, fmt.tprintf("That clip's web video is too large to upload: %d KiB, the limit is %d KiB. Render a lower video quality or a shorter clip.", len(mp4_data) / 1024, CLIPS_MP4_MAX_BYTES / 1024)
		if len(mp4_data) < 12 || string(mp4_data[4:8]) != "ftyp" do return "", false, "That clip's .mp4 video couldn't be read; render it again on the Clips page."
		mp4_b64 = base64.encode(mp4_data, allocator = context.allocator)
		if mp4_b64 == "" do return "", false, "The client couldn't encode the clip's web video."
	}
	// the game's own sounds, when the clip has a video to play them behind (a silent
	// match has none, and older clips have no .game.wav)
	game_b64 := ""
	defer if len(game_b64) > 0 do delete(game_b64)
	if video_b64 != "" {
		if game_data, gerr := os.read_entire_file(demo.game_audio_path(lc.listing.name), context.allocator); gerr == nil {
			defer delete(game_data)
			if len(game_data) > 0 {
				if len(game_data) > CLIP_GAME_AUDIO_MAX_BYTES do return "", false, fmt.tprintf("That clip's game audio is too large to upload: %d KiB, the limit is %d KiB.", len(game_data) / 1024, CLIP_GAME_AUDIO_MAX_BYTES / 1024)
				game_b64 = base64.encode(game_data, allocator = context.allocator)
				if game_b64 == "" do return "", false, "The client couldn't encode the clip's game audio."
			}
		}
	}
	demo_b64 := base64.encode(data, allocator = context.allocator)
	if demo_b64 == "" do return "", false, "The client couldn't encode the clip's demo."
	defer delete(demo_b64)
	map_name := utils.short_string_text(&lc.listing.header.map_name)
	duration_seconds := clips_duration_seconds(lc.listing.header.ticks)
	if video_b64 != "" && lc.edited && video_seconds > 0 do duration_seconds = video_seconds
	raw: []u8
	jerr: json.Marshal_Error
	if video_b64 != "" {
		payload := Clips_Wire_Upload_Video {
			title            = title,
			map_name         = map_name,
			duration_seconds = duration_seconds,
			demo_base64      = demo_b64,
			voice_base64     = voice_b64,
			video_base64     = video_b64,
			mp4_base64       = mp4_b64,
			game_audio_base64 = game_b64,
			video_start_ms   = video_start,
		}
		raw, jerr = json.marshal(payload, allocator = context.allocator)
	} else {
		payload := Clips_Wire_Upload {
			title            = title,
			map_name         = map_name,
			duration_seconds = duration_seconds,
			demo_base64      = demo_b64,
			voice_base64     = voice_b64,
		}
		raw, jerr = json.marshal(payload, allocator = context.allocator)
	}
	if jerr != nil do return "", false, "The client couldn't build the upload request."
	if len(raw) > CLIPS_REQUEST_MAX_BYTES do return "", false, fmt.tprintf("The clip is too large to upload in one request (the website takes %d MiB). Try a lower clip video setting or a shorter clip length.", CLIPS_REQUEST_MAX_BYTES >> 20)
	return string(raw), true, ""
}

@(private = "file")
clips_start_upload :: proc(menu: ^Menu, c: ^Clips_Page) {
	if !clips_signed_in(menu) {
		clips_set_error(c, "Sign in on the Gather page to upload clips.")
		return
	}
	if c.selected_local < 0 || c.selected_local >= len(c.local) {
		clips_set_error(c, "Save a clip in game first.")
		return
	}
	limit := clips_limit(c)
	if c.uploaded >= limit {
		clips_set_error(c, fmt.tprintf("You have reached the clip limit (%d of %d uploaded); delete a clip in the community list first.", c.uploaded, limit))
		return
	}
	base := clips_platform_url(menu)
	if base == "" {
		clips_set_error(c, "Set the account website on the Gather page first.")
		return
	}
	lc := &c.local[c.selected_local]
	if !lc.has_video || !lc.has_mp4 {
		// EDIT and UPLOAD render what they need before they start.
		clips_request_render(c, lc.listing.name, .Upload)
		return
	}
	title := strings.trim_space(c.title)
	if title == "" do title = clips_default_title(&lc.listing)
	title = strings.trim_space(clips_truncate(title, CLIP_TITLE_MAX))
	if title == "" do title = clips_truncate(lc.listing.name, CLIP_TITLE_MAX)
	body, ok, why := clips_build_upload(lc, title)
	if !ok {
		clips_set_error(c, why)
		return
	}
	url := strings.concatenate({base, "/api/clips"}, context.temp_allocator)
	f := clips_fetch_new(.Upload, "POST", url, body, menu.config.account.token)
	utils.short_string_set(&f.clip_title, title)
	utils.short_string_set(&f.uploaded_name, lc.listing.name)
	if !clips_fetch_go(c, f) {
		clips_set_error(c, "The upload couldn't be started.")
		return
	}
	c.busy = .Upload
	c.busy_id = 0
	clips_set_status(c, fmt.tprintf("Uploading \"%s\"...", title), false)
}

// Where one of a clip's files lives on the website: /api/clips/{id}/{leaf} ("demo",
// "voice", "source" for the original AVI, "game" for the game-sounds WAV).
clips_download_url :: proc(base: string, id: i64, leaf: string) -> string {
	return strings.concatenate({base, fmt.tprintf("/api/clips/%d/%s", id, leaf)}, context.temp_allocator)
}

@(private = "file")
clips_start_report :: proc(menu: ^Menu, c: ^Clips_Page, clip: ^Clips_Info) {
	base := clips_platform_url(menu)
	if base == "" {
		clips_set_error(c, "Set the account website on the Gather page first.")
		return
	}
	url := strings.concatenate({base, fmt.tprintf("/api/clips/%d/report", clip.id)}, context.temp_allocator)
	f := clips_fetch_new(.Report, "POST", url, "", menu.config.account.token)
	f.clip_id = clip.id
	utils.short_string_set(&f.clip_title, utils.short_string_text(&clip.title))
	if !clips_fetch_go(c, f) {
		clips_set_error(c, "The report couldn't be started.")
		return
	}
	c.busy = .Report
	c.busy_id = clip.id
	clips_set_status(c, fmt.tprintf("Reporting \"%s\"...", utils.short_string_text(&clip.title)), false)
}

@(private = "file")
clips_start_delete :: proc(menu: ^Menu, c: ^Clips_Page, clip: ^Clips_Info) {
	if !clips_signed_in(menu) {
		clips_set_error(c, "Sign in on the Gather page to delete your clips.")
		return
	}
	base := clips_platform_url(menu)
	if base == "" {
		clips_set_error(c, "Set the account website on the Gather page first.")
		return
	}
	url := strings.concatenate({base, fmt.tprintf("/api/clips/%d", clip.id)}, context.temp_allocator)
	f := clips_fetch_new(.Delete, "DELETE", url, "", menu.config.account.token)
	f.clip_id = clip.id
	utils.short_string_set(&f.clip_title, utils.short_string_text(&clip.title))
	if !clips_fetch_go(c, f) {
		clips_set_error(c, "The delete couldn't be started.")
		return
	}
	c.busy = .Delete
	c.busy_id = clip.id
	clips_set_status(c, fmt.tprintf("Deleting \"%s\"...", utils.short_string_text(&clip.title)), false)
}

// ---------------------------------------------------------------------------------
// Taking the answers

@(private = "file")
clips_take_list :: proc(c: ^Clips_Page, f: ^Clips_Fetch) {
	c.list_wanted = false // this answer is the list that was asked for
	if !f.ok || f.status != 200 {
		c.community_status = .Failed
		utils.short_string_set(&c.community_error, clips_reply_error(f.reply, f.status))
		return
	}
	reply: Clips_Wire_List
	if err := json.unmarshal(f.reply, &reply, allocator = context.temp_allocator); err != nil {
		c.community_status = .Failed
		utils.short_string_set(&c.community_error, "The website sent a clip list the client couldn't read.")
		return
	}
	virtual.arena_free_all(&c.arena)
	c.clips = nil
	c.featured = {}
	c.featured_set = false
	if len(reply.clips) > 0 {
		list := make([]Clips_Info, len(reply.clips), virtual.arena_allocator(&c.arena))
		for wire, i in reply.clips do clips_info_from_wire(&list[i], wire)
		c.clips = list
	}
	if reply.featured.id != 0 || reply.featured.title != "" {
		clips_info_from_wire(&c.featured, reply.featured)
		c.featured_set = true
	}
	utils.short_string_set(&c.week, reply.week)
	limit := reply.max_per_player
	if limit <= 0 do limit = CLIPS_PER_PLAYER
	c.max_per_player = limit
	c.uploaded = max(reply.uploaded, 0)
	c.community_status = .Ready
	c.community_error = {}
}

@(private = "file")
clips_take_upload :: proc(c: ^Clips_Page, f: ^Clips_Fetch) {
	title := utils.short_string_text(&f.clip_title)
	if f.ok && f.status == 201 {
		clips_set_status(c, fmt.tprintf("Uploaded \"%s\".", title), false)
		limit := clips_limit(c)
		if c.uploaded < limit do c.uploaded += 1
		c.list_wanted = true // the authoritative count and the new row
		return
	}
	switch f.status {
	case 401:
		clips_set_error(c, "That session expired. Sign in again on the Gather page to upload.")
	case 409:
		clips_set_error(c, clips_reply_error(f.reply, f.status))
		c.list_wanted = true // the count is at the limit now
	case:
		clips_set_error(c, clips_reply_error(f.reply, f.status))
	}
}

@(private = "file")
clips_take_report :: proc(c: ^Clips_Page, f: ^Clips_Fetch) {
	title := utils.short_string_text(&f.clip_title)
	if f.ok && f.status == 200 {
		reply: Clips_Wire_Report
		removed := false
		if json.unmarshal(f.reply, &reply, allocator = context.temp_allocator) == nil do removed = reply.removed
		if removed {
			clips_set_status(c, fmt.tprintf("Reported. \"%s\" reached 3 reports and was removed.", title), false)
		} else {
			clips_set_status(c, "Reported. Thank you; the website's moderators will look at it.", false)
		}
		c.list_wanted = true
		return
	}
	switch f.status {
	case 404:
		clips_set_error(c, "That clip is already gone.")
		c.list_wanted = true
	case:
		clips_set_error(c, clips_reply_error(f.reply, f.status))
	}
}

@(private = "file")
clips_take_delete :: proc(c: ^Clips_Page, f: ^Clips_Fetch) {
	title := utils.short_string_text(&f.clip_title)
	if f.ok || f.status == 204 {
		clips_set_status(c, fmt.tprintf("Deleted \"%s\" from the website.", title), false)
		c.list_wanted = true
		return
	}
	switch f.status {
	case 401:
		clips_set_error(c, "That session expired. Sign in again on the Gather page to delete clips.")
	case 403:
		clips_set_error(c, "You can only delete your own clips.")
	case 404:
		clips_set_error(c, "That clip is already gone.")
		c.list_wanted = true
	case:
		clips_set_error(c, clips_reply_error(f.reply, f.status))
	}
}

@(private = "file")
clips_take :: proc(k: ^ui.Kit, c: ^Clips_Page, f: ^Clips_Fetch) {
	_ = k
	switch f.kind {
	case .List:   clips_take_list(c, f)
	case .Upload: clips_take_upload(c, f)
	case .Report: clips_take_report(c, f)
	case .Delete: clips_take_delete(c, f)
	}
}

// ---------------------------------------------------------------------------------
// The page's life (called every frame by the menu)

clips_init :: proc(menu: ^Menu) {
	c := &clips_page
	if c.initialized do clips_destroy(menu) // let go of anything left from before
	c^ = {}
	_ = virtual.arena_init_growing(&c.arena)
	_ = virtual.arena_init_growing(&c.text_arena)
	c.local = make([dynamic]Clips_Local)
	c.selected_local = -1
	c.max_per_player = CLIPS_PER_PLAYER
	c.initialized = true
}

clips_destroy :: proc(menu: ^Menu) {
	_ = menu
	c := &clips_page
	if !c.initialized do return
	clips_editor_close(menu) // the editor's preview stops its audio with the page
	clip_player_close_owner(.Overlay) // the overlay's player stops its audio with the page
	if c.fetch != nil {
		clips_fetch_free(c.fetch)
		c.fetch = nil
	}
	clips_local_clear(c)
	delete(c.local)
	virtual.arena_destroy(&c.arena)
	virtual.arena_destroy(&c.text_arena)
	c^ = {}
}

// The boot popup's PLAY CLIP: once the Clips tab is open and its list (with the featured
// clip) has come, the featured clip is played at once (windowed when it has a source,
// full screen when it is an older clip).
clips_play_featured :: proc() {
	clips_page.play_featured_wanted = true
}

// Each frame: a finished request taken, a requested demo played, the overlay's download
// and input handled, and on the page the local list read and the community's list asked
// for. No request is made off the page or without a reason.
clips_update :: proc(menu: ^Menu) {
	k := &menu.kit
	c := &clips_page
	if !c.initialized do clips_init(menu) // a menu opened while the old one's destroy ran after it
	if c.fetch != nil && sync.atomic_load(&c.fetch.done) {
		f := c.fetch
		c.fetch = nil
		c.busy = .None
		c.busy_id = 0
		clips_take(k, c, f)
		clips_fetch_free(f)
	}
	if c.delete_local_wanted do clips_do_local_delete(k, c)
	if c.play_wanted && menu.request == nil {
		c.play_wanted = false
		menu.request = Play_Demo{utils.short_string_text(&c.play_name)}
	}
	on := menu.page == .Clips && !menu.in_game
	if !on {
		c.on_page = false
		c.play_featured_wanted = false
		c.play_request = {}
		c.edit_wanted = false
		c.render_wanted = false
		if c.editor.open do clips_editor_close(menu)
		if c.demo_pending {
			// the download keeps caching into demos/; the replay is not started off the page
			c.demo_pending = false
			c.busy = .None
			c.busy_id = 0
		}
		clips_overlay_close(menu)
		return
	}
	if !c.on_page {
		c.on_page = true
		c.local_listed = false
		c.list_wanted = true
		c.confirm_local = {}
	}
	if !c.local_listed {
		clips_local_reload(k, c)
		c.local_listed = true
	}
	if c.render_wanted && menu.request == nil {
		c.render_wanted = false
		menu.request = Render_Clip{utils.short_string_text(&c.render_name), c.render_then, c.render_force}
	}
	if c.fetch == nil && c.list_wanted && !c.demo_pending {
		c.list_wanted = false
		clips_start_list(menu, c)
	}
	if c.play_featured_wanted && c.fetch == nil && c.busy == .None && c.featured_set {
		c.play_featured_wanted = false
		c.play_request = {kind = .Community, clip = c.featured}
	}
	if c.edit_wanted && menu.request == nil {
		c.edit_wanted = false
		clips_editor_open(menu, c, utils.short_string_text(&c.edit_name))
	}
	if c.editor.open {
		clips_editor_update(menu, c)
	} else if c.overlay.open {
		clips_overlay_update(menu, c)
	}
	if c.demo_pending do clips_demo_pending_update(menu, c)
	if c.play_request.kind != .None {
		req := c.play_request
		c.play_request = {}
		switch req.kind {
		case .None:
		case .Community:
			clip := req.clip
			clips_start_play_community(menu, c, &clip)
		case .Local:
			clips_start_play_local(menu, c, utils.short_string_text(&req.local_name), utils.short_string_text(&req.local_title), utils.short_string_text(&req.local_meta))
		}
	}
}

// ---------------------------------------------------------------------------------
// Playing a clip: the windowed overlay, and the older full-screen replay

CLIP_OVERLAY_PAD :: f32(18)
CLIP_OVERLAY_BTN_H :: f32(28)

Clip_Overlay_Layout :: struct {
	x, y, w, h:     f32,
	inner_x:        f32,
	inner_w:        f32,
	heading_y:      f32,
	title_y:        f32,
	meta_y:         f32,
	note_y:         f32,
	video:          rl.Rectangle,
	controls_y:     f32,
	close:          rl.Rectangle,
	toggle:         rl.Rectangle,
	retry:          rl.Rectangle,
	demo:           rl.Rectangle,
	toggle_caption: string,
	has_toggle:     bool,
	has_retry:      bool,
	has_demo:       bool,
}

// The overlay's video: 16:9, as large as the view allows while leaving room for the
// title above and the controls below. The same size for every state, so the panel does
// not jump as a download finishes or fails.
clip_overlay_video_size :: proc(view_w: f32) -> (w, h: f32) {
	max_w := min(view_w - 120, 820)
	if max_w < 160 do max_w = 160
	max_h := min(f32(ui.VIEW_HEIGHT) - 180, max_w * 9 / 16)
	if max_h < 90 do max_h = 90
	w = min(max_w, max_h * 16 / 9)
	h = w * 9 / 16
	return
}

// The overlay's box, video and buttons. Shared by the input and the drawing, so what is
// seen and what is clicked are the same.
clips_overlay_layout :: proc(k: ^ui.Kit, o: ^Clip_Overlay) -> (lay: Clip_Overlay_Layout) {
	u := k.ui
	video_w, video_h := clip_overlay_video_size(u.width)
	lay.inner_w = video_w
	lay.w = video_w + 2 * CLIP_OVERLAY_PAD
	lay.x = (u.width - lay.w) / 2
	lay.inner_x = lay.x + CLIP_OVERLAY_PAD

	heading_h := ui.height_of(u, ui.SECTION)
	title_h := site_text_height(k, ui.BOLD, utils.short_string_text(&o.title), lay.inner_w)
	if title_h <= 0 do title_h = ui.height_of(u, ui.BOLD)
	meta_h := ui.height_of(u, ui.TINY)
	warning := utils.short_string_text(&o.warning) if o.state == .Playing else ""
	note_h := ui.height_of(u, ui.TINY) if warning != "" else 0

	top := f32(16)
	heading_rel := top
	title_rel := heading_rel + heading_h + 6
	meta_rel := title_rel + title_h + 4
	note_rel := meta_rel + meta_h + 4
	video_rel := note_rel + note_h + (8 if note_h > 0 else 6)
	controls_rel := video_rel + video_h + 12
	h := controls_rel + CLIP_OVERLAY_BTN_H + 16

	lay.h = h
	lay.y = (ui.VIEW_HEIGHT - h) / 2
	if lay.y < 8 do lay.y = 8
	lay.heading_y = lay.y + heading_rel
	lay.title_y = lay.y + title_rel
	lay.meta_y = lay.y + meta_rel
	lay.note_y = lay.y + note_rel
	lay.video = {lay.inner_x, lay.y + video_rel, video_w, video_h}
	lay.controls_y = lay.y + controls_rel

	close_w := max(ui.width_of(u, ui.BUTTON, "CLOSE") + 28, 76)
	retry_w := max(ui.width_of(u, ui.BUTTON, "RETRY") + 28, 76)
	demo_w := max(ui.width_of(u, ui.BUTTON, "PLAY DEMO") + 28, 96)
	toggle_caption := "PLAY"
	if clip_player_ended() do toggle_caption = "PLAY AGAIN"
	else if clip_player_playing() do toggle_caption = "PAUSE"
	lay.toggle_caption = toggle_caption
	toggle_w := max(ui.width_of(u, ui.BUTTON, toggle_caption) + 28, 76)

	lay.close = {lay.inner_x + lay.inner_w - close_w, lay.controls_y, close_w, CLIP_OVERLAY_BTN_H}
	switch o.state {
	case .Loading:
	case .Playing:
		lay.has_toggle = true
		lay.toggle = {lay.inner_x, lay.controls_y, toggle_w, CLIP_OVERLAY_BTN_H}
	case .Error:
		if o.open_failed && o.is_local {
			lay.has_demo = true
			lay.demo = {lay.inner_x, lay.controls_y, demo_w, CLIP_OVERLAY_BTN_H}
		} else {
			lay.has_retry = true
			lay.retry = {lay.inner_x, lay.controls_y, retry_w, CLIP_OVERLAY_BTN_H}
		}
	}
	return
}

// The featured clip's line in the overlay: "by author · map · m:ss · date".
@(private = "file")
clips_community_meta :: proc(clip: ^Clips_Info) -> string {
	return fmt.tprintf("by %s  ·  %s  ·  %s  ·  %s",
		utils.short_string_text(&clip.author), utils.short_string_text(&clip.map_name),
		clips_duration_text(clip.duration_seconds), clips_date_text(clip.created_at))
}

// A local clip's meta line, as its row shows it: map · length · recorded · media.
@(private = "file")
clips_local_meta :: proc(lc: ^Clips_Local) -> string {
	media := clips_media_text(lc.has_voice, lc.has_video, lc.has_game_audio)
	if media == "" do media = "none"
	if lc.edited do media = fmt.tprintf("%s  ·  edited", media)
	if lc.has_video && !lc.has_mp4 do media = fmt.tprintf("%s  ·  video not encoded yet", media)
	length := demo.ticks_text(lc.listing.header.ticks)
	if lc.edited && lc.edited_seconds > 0 do length = clips_duration_text(lc.edited_seconds)
	return fmt.tprintf("%s  ·  %s  ·  %s  ·  %s",
		utils.short_string_text(&lc.listing.header.map_name), length,
		lc.listing.recorded, media)
}

// A community clip pressed PLAY: one with a source AVI opens in the windowed overlay
// (its source, game audio and voice cached in demos/ first); an older clip without one
// keeps the full-screen demo replay.
clips_start_play_community :: proc(menu: ^Menu, c: ^Clips_Page, clip: ^Clips_Info) {
	switch clips_play_mode(clip.has_source) {
	case .Overlay:
		clips_overlay_open_community(menu, c, clip)
	case .Replay:
		clips_start_demo_play(menu, c, clip)
	}
}

// A local clip pressed PLAY: with its .avi beside the demo it opens in the windowed
// overlay (with the .wav and .game.wav beside it, each optional); without one it keeps
// the full-screen replay.
clips_start_play_local :: proc(menu: ^Menu, c: ^Clips_Page, name, title, meta: string) {
	switch clips_play_mode(utils.file_exists(demo.avi_path(name))) {
	case .Overlay:
		clips_overlay_open_local(menu, c, name, title, meta)
	case .Replay:
		utils.short_string_set(&c.play_name, name)
		c.play_wanted = true
	}
}

// Opens the overlay on a community clip with a source video: the cached files are used
// when already in demos/, and whatever is missing is fetched into demos/ in the
// background while the overlay shows its loading note.
@(private = "file")
clips_overlay_open_community :: proc(menu: ^Menu, c: ^Clips_Page, clip: ^Clips_Info) {
	name := clip_community_name(clip.id)
	title := utils.short_string_text(&clip.title)
	clip_player_close()
	c.overlay = {
		open      = true,
		state     = .Loading,
		is_local  = false,
		clip_id   = clip.id,
		has_voice = clip.has_voice,
		has_game  = clip.has_game_audio,
	}
	utils.short_string_set(&c.overlay.name, name)
	utils.short_string_set(&c.overlay.title, title)
	utils.short_string_set(&c.overlay.meta, clips_community_meta(clip))
	if clip_media_missing(name, .Source, clip.has_voice, clip.has_game_audio) == {} {
		if clip_player_open(.Overlay, name, false, clip.has_voice, clip.has_game_audio) {
			c.overlay.state = .Playing
		} else {
			c.overlay.state = .Error
			c.overlay.open_failed = true
			utils.short_string_set(&c.overlay.error, "The clip's video couldn't be opened. RETRY downloads it again.")
		}
		return
	}
	if !clip_media_start(menu, name, .Source, clip.has_voice, clip.has_game_audio, clip.id, title) {
		c.overlay.state = .Error
		utils.short_string_set(&c.overlay.error, "The clip's video download couldn't be started. Check the account website on the Gather page.")
	}
}

// Opens the overlay on a local clip whose .avi is beside its demo.
@(private = "file")
clips_overlay_open_local :: proc(menu: ^Menu, c: ^Clips_Page, name, title, meta: string) {
	_ = menu
	clip_player_close()
	c.overlay = {open = true, state = .Loading, is_local = true}
	utils.short_string_set(&c.overlay.name, name)
	utils.short_string_set(&c.overlay.title, title)
	utils.short_string_set(&c.overlay.meta, meta)
	if clip_player_open(.Overlay, name, true, false, false) {
		c.overlay.state = .Playing
		return
	}
	c.overlay.state = .Error
	c.overlay.open_failed = true
	utils.short_string_set(&c.overlay.error, "The clip's video couldn't be opened. PLAY DEMO replays it full screen.")
}

// The older clip's replay: the demo (and its voice) cached in demos/ as
// community_<id>.srdm / .wav, and the Play_Demo request once it is there.
@(private = "file")
clips_start_demo_play :: proc(menu: ^Menu, c: ^Clips_Page, clip: ^Clips_Info) {
	name := clip_community_name(clip.id)
	title := utils.short_string_text(&clip.title)
	if clip_media_missing(name, .Demo, clip.has_voice, false) == {} {
		utils.short_string_set(&c.play_name, name)
		c.play_wanted = true
		clips_set_status(c, fmt.tprintf("Playing \"%s\".", title), false)
		return
	}
	c.demo_pending = true
	c.demo_has_voice = clip.has_voice
	c.demo_clip_id = clip.id
	utils.short_string_set(&c.demo_name, name)
	utils.short_string_set(&c.demo_title, title)
	if !clip_media_start(menu, name, .Demo, clip.has_voice, false, clip.id, title) {
		c.demo_pending = false
		clips_set_error(c, "The clip download couldn't be started. Check the account website on the Gather page.")
		return
	}
	c.busy = .Download
	c.busy_id = clip.id
	clips_set_status(c, fmt.tprintf("Downloading \"%s\"...", title), false)
}

// Each frame while an older clip's demo is downloading: the replay is asked for when the
// demo and voice are cached, or the error is shown.
@(private = "file")
clips_demo_pending_update :: proc(menu: ^Menu, c: ^Clips_Page) {
	if !c.demo_pending do return
	name := utils.short_string_text(&c.demo_name)
	title := utils.short_string_text(&c.demo_title)
	res := clip_media_poll(name, .Demo, c.demo_has_voice, false)
	switch res.state {
	case .Loading:
	case .Ready:
		c.demo_pending = false
		c.busy = .None
		c.busy_id = 0
		utils.short_string_set(&c.play_name, name)
		c.play_wanted = true
		if res.warning.length > 0 {
			clips_set_status(c, utils.short_string_text(&res.warning), true)
		} else {
			clips_set_status(c, fmt.tprintf("Playing \"%s\".", title), false)
		}
	case .Failed:
		c.demo_pending = false
		c.busy = .None
		c.busy_id = 0
		clips_set_error(c, utils.short_string_text(&res.error))
	case .None:
		// The job went away without producing the demo: ask for it once more.
		if !clip_media_start(menu, name, .Demo, c.demo_has_voice, false, c.demo_clip_id, title) {
			c.demo_pending = false
			c.busy = .None
			c.busy_id = 0
			clips_set_error(c, "The clip download couldn't be started.")
		}
	}
}

// Each frame while the overlay is open: its download's progress and player opened when
// ready, then its input (Escape/CLOSE, pause/resume, RETRY, PLAY DEMO). While it is open
// it swallows the frame's input, so the page under it takes nothing.
@(private = "file")
clips_overlay_update :: proc(menu: ^Menu, c: ^Clips_Page) {
	o := &c.overlay
	if !o.open do return
	if o.state == .Loading {
		name := utils.short_string_text(&o.name)
		res := clip_media_poll(name, .Source, o.has_voice, o.has_game)
		switch res.state {
		case .Loading:
		case .Ready:
			if clip_player_open(.Overlay, name, false, o.has_voice, o.has_game) {
				o.state = .Playing
				o.open_failed = false
				o.error = {}
				o.warning = res.warning
			} else {
				o.state = .Error
				o.open_failed = true
				utils.short_string_set(&o.error, "The clip's video couldn't be opened. RETRY downloads it again.")
			}
		case .Failed:
			o.state = .Error
			o.open_failed = false
			o.error = res.error
		case .None:
			// The download went away without producing the files: ask for them once more.
			if !clip_media_start(menu, name, .Source, o.has_voice, o.has_game, o.clip_id, utils.short_string_text(&o.title)) {
				o.state = .Error
				utils.short_string_set(&o.error, "The clip's video download couldn't be started.")
			}
		}
	}
	clips_overlay_input(menu, c)
}

@(private = "file")
Clips_Overlay_Action :: enum {
	None,
	Close,
	Toggle,
	Retry,
	Play_Demo,
}

@(private = "file")
clips_overlay_input :: proc(menu: ^Menu, c: ^Clips_Page) {
	k := &menu.kit
	o := &c.overlay
	g := &k.gathered
	lay := clips_overlay_layout(k, o)
	action := Clips_Overlay_Action.None
	if g.back || rl.IsKeyPressed(.ESCAPE) {
		action = .Close
	} else if g.enter {
		switch o.state {
		case .Playing: action = .Toggle
		case .Error:
			if lay.has_retry do action = .Retry
			else if lay.has_demo do action = .Play_Demo
		case .Loading:
		}
	} else if g.click && k.ui != nil {
		mouse := k.ui.mouse
		switch {
		case ui.inside(mouse, lay.close.x, lay.close.y, lay.close.width, lay.close.height):
			action = .Close
		case lay.has_toggle && ui.inside(mouse, lay.toggle.x, lay.toggle.y, lay.toggle.width, lay.toggle.height):
			action = .Toggle
		case lay.has_retry && ui.inside(mouse, lay.retry.x, lay.retry.y, lay.retry.width, lay.retry.height):
			action = .Retry
		case lay.has_demo && ui.inside(mouse, lay.demo.x, lay.demo.y, lay.demo.width, lay.demo.height):
			action = .Play_Demo
		case o.state == .Playing && ui.inside(mouse, lay.video.x, lay.video.y, lay.video.width, lay.video.height):
			action = .Toggle
		}
	}
	clip_modal_consume(menu)
	switch action {
	case .None:
	case .Close:
		if o.state == .Loading && clip_media_busy(utils.short_string_text(&o.name), .Source) {
			clips_set_status(c, "Closed the player. The clip keeps downloading in the background; press PLAY again when it is ready.", false)
		}
		clips_overlay_close(menu)
	case .Toggle:
		clip_player_toggle()
	case .Retry:
		clips_overlay_retry(menu, c)
	case .Play_Demo:
		// A local clip whose .avi the player couldn't open still has its demo: replay that
		// full screen as before.
		if o.is_local {
			utils.short_string_set(&c.play_name, utils.short_string_text(&o.name))
			clips_overlay_close(menu)
			c.play_wanted = true
		}
	}
}

// RETRY in the overlay: a cached file the player couldn't open is removed so it is
// fetched afresh; otherwise the missing files are asked for again.
@(private = "file")
clips_overlay_retry :: proc(menu: ^Menu, c: ^Clips_Page) {
	o := &c.overlay
	if o.is_local do return // a local clip's files are never fetched again or forgotten here
	name := utils.short_string_text(&o.name)
	title := utils.short_string_text(&o.title)
	if o.open_failed {
		clip_media_forget_source(name)
		o.open_failed = false
	}
	clip_player_close_owner(.Overlay)
	o.state = .Loading
	o.error = {}
	o.warning = {}
	if !clip_media_start(menu, name, .Source, o.has_voice, o.has_game, o.clip_id, title) {
		o.state = .Error
		utils.short_string_set(&o.error, "The clip's video download couldn't be started.")
	}
}

// Closes the overlay and stops its player's audio. A download still going keeps caching
// into demos/ in the background.
clips_overlay_close :: proc(menu: ^Menu) {
	_ = menu
	clip_player_close_owner(.Overlay)
	clips_page.overlay = {}
}

clips_overlay_is_open :: proc() -> bool {
	return clips_page.overlay.open
}

// Where the open overlay's player draws, in view units, for menu_draw's last pass.
clips_overlay_video_rect_now :: proc(k: ^ui.Kit) -> (rect: rl.Rectangle, ok: bool) {
	c := &clips_page
	if !c.overlay.open do return
	lay := clips_overlay_layout(k, &c.overlay)
	return lay.video, true
}

// The menu left the Clips page: the overlay, the editor and their players go with it.
clips_page_leave :: proc(menu: ^Menu) {
	clips_overlay_close(menu)
	clips_editor_close(menu)
	clips_page.play_request = {}
	clips_page.edit_wanted = false
}

// Draws the overlay over the page: the dimmed menu, the panel, the title and meta, the
// video's well with the loading/error note (the playing video is drawn last by
// menu_draw, through clip_modal_draw_video) and the controls. Its input was taken in
// clips_overlay_update.
clips_overlay_draw :: proc(menu: ^Menu, u: ^ui.Ui) {
	c := &clips_page
	o := &c.overlay
	if !o.open do return
	k := &menu.kit
	lay := clips_overlay_layout(k, o)

	ui.rect(u, 0, 0, u.width, ui.VIEW_HEIGHT, {0, 0, 0, 178}) // the menu, dimmed
	ui.rrect(u, lay.x + 3, lay.y + 5, lay.w, lay.h, ui.RADIUS + 3, ui.SHADE)
	ui.box(u, lay.x, lay.y, lay.w, lay.h, ui.POPUP, ui.POPUP_EDGE)
	ui.rrect(u, lay.inner_x, lay.y, 34, 2, 1, ui.ACCENT) // an accent mark at its top

	ui.text_at(k, ui.SECTION, "CLIP", lay.inner_x, lay.heading_y, ui.ACCENT)
	site_draw_text(k, ui.BOLD, utils.short_string_text(&o.title), lay.inner_x, lay.title_y, lay.inner_w, ui.TEXT)
	ui.text_fit(k, ui.TINY, utils.short_string_text(&o.meta), lay.inner_x, lay.meta_y + ui.height_of(u, ui.TINY) / 2, lay.inner_w, ui.MUTED)
	if warning := utils.short_string_text(&o.warning); warning != "" && o.state == .Playing {
		ui.text_fit(k, ui.TINY, warning, lay.inner_x, lay.note_y + ui.height_of(u, ui.TINY) / 2, lay.inner_w, ui.WARN)
	}

	// The player fills this well with black and the frame; while loading or failing it
	// carries the note instead.
	ui.box(u, lay.video.x, lay.video.y, lay.video.width, lay.video.height, {0, 0, 0, 235}, ui.LINE)
	switch o.state {
	case .Loading:
		clip_note_center(k, lay.video, "Loading the clip...", ui.BODY, ui.MUTED)
	case .Error:
		clip_note_center(k, lay.video, utils.short_string_text(&o.error), ui.BODY, ui.WARN)
	case .Playing:
	}

	if lay.has_toggle {
		clip_modal_draw_button(k, lay.toggle, lay.toggle_caption, false)
		clock := fmt.tprintf("%s / %s", clip_clock_text(clip_player_position()), clip_clock_text(clip_player_duration()))
		ui.text_mid(k, ui.TINY, clock, lay.toggle.x + lay.toggle.width + 10, lay.controls_y + CLIP_OVERLAY_BTN_H / 2, ui.MUTED)
	}
	if lay.has_retry do clip_modal_draw_button(k, lay.retry, "RETRY", true)
	if lay.has_demo do clip_modal_draw_button(k, lay.demo, "PLAY DEMO", true)
	clip_modal_draw_button(k, lay.close, "CLOSE", false)
}

// ---------------------------------------------------------------------------------
// The page

@(private = "file")
clips_action_widths :: proc(k: ^ui.Kit, captions: []string) -> (widths: [4]f32, total: f32) {
	for caption, i in captions {
		widths[i] = max(ui.width_of(k.ui, ui.BUTTON, caption) + 20, 44)
		total += widths[i]
	}
	if len(captions) > 1 do total += f32(len(captions) - 1) * 5
	return
}

// A clip's action buttons, right-aligned at `right`: PLAY (primary where a card has the
// room), REPORT/REPORTED and DELETE. None while another request is in flight.
@(private = "file")
clips_clip_buttons :: proc(menu: ^Menu, c: ^Clips_Page, clip: ^Clips_Info, right, y: f32, primary_play := false) -> Clips_Action {
	k := &menu.kit
	busy := clips_busy(c)
	show_report := !clip.mine
	show_delete := clip.mine
	play_caption := "PLAY"
	report_caption := "REPORTED" if clip.reported else "REPORT"
	captions: [3]string
	count := 0
	captions[count] = play_caption
	count += 1
	if show_report {
		captions[count] = report_caption
		count += 1
	}
	if show_delete {
		captions[count] = "DELETE"
		count += 1
	}
	widths, total := clips_action_widths(k, captions[:count])
	x := right - total
	action := Clips_Action.None
	if ui.button_at(k, x, y, widths[0], 20, captions[0], primary_play, busy) do action = .Play
	x += widths[0] + 5
	button := 1
	if show_report {
		if ui.button_at(k, x, y, widths[button], 20, captions[button], false, busy || clip.reported) && !clip.reported do action = .Report
		x += widths[button] + 5
		button += 1
	}
	if show_delete {
		if ui.button_at(k, x, y, widths[button], 20, "DELETE", false, busy) do action = .Delete
	}
	return action
}

@(private = "file")
clips_do_action :: proc(menu: ^Menu, c: ^Clips_Page, clip: ^Clips_Info, action: Clips_Action) {
	switch action {
	case .Play:
		// Handed to the next clips_update, which opens the overlay (or starts the older
		// clip's demo download) on the update side of the frame.
		if clip != nil do c.play_request = {kind = .Community, clip = clip^}
	case .Report: clips_start_report(menu, c, clip)
	case .Delete: clips_start_delete(menu, c, clip)
	case .None:
	}
}

@(private = "file")
clips_featured_draw :: proc(menu: ^Menu, c: ^Clips_Page) {
	k := &menu.kit
	u := k.ui
	clip := &c.featured
	r := ui.row(k, CLIP_CARD_H, false)
	if !r.shown do return
	ui.box(u, r.x, r.y + 2, r.w, r.h - 6, ui.WELL, ui.LINE)
	ui.rrect(u, r.x + 2, r.y + 8, 2, r.h - 18, 1, ui.ACCENT)
	header := "CLIP OF THE WEEK"
	ui.text_at(k, ui.SECTION, header, r.x + 14, r.y + 10, ui.ACCENT)
	if week := utils.short_string_text(&c.week); week != "" {
		hw := ui.width_of(u, ui.SECTION, header)
		ui.text_at(k, ui.TINY, week, r.x + 14 + hw + 12, r.y + 13, ui.FAINT)
	}
	ui.text_fit(k, ui.BOLD, utils.short_string_text(&clip.title), r.x + 14, r.y + 36, r.w - 28, ui.TEXT)
	meta := fmt.tprintf("by %s  ·  %s  ·  %s  ·  %s",
		utils.short_string_text(&clip.author), utils.short_string_text(&clip.map_name),
		clips_duration_text(clip.duration_seconds), clips_date_text(clip.created_at))
	if media := clips_media_text(clip.has_voice, clip.has_source, clip.has_game_audio); media != "" {
		meta = fmt.tprintf("%s  ·  %s", meta, media)
	}
	ui.text_fit(k, ui.BODY, meta, r.x + 14, r.y + 56, r.w - 28, ui.MUTED)
	action := clips_clip_buttons(menu, c, clip, r.x + r.w - 14, r.y + 68, primary_play = true)
	clips_do_action(menu, c, clip, action)
}

@(private = "file")
clips_recording_draw :: proc(menu: ^Menu) {
	k := &menu.kit
	u := k.ui
	x, w := k.x, k.w
	ui.section(k, "CLIP RECORDING")
	y := k.y

	// the clip key's length: how much of the game it saves
	label := "Clip length"
	ui.text_mid(k, ui.BODY, label, x + 10, y + ui.CTRL_H / 2, ui.MUTED)
	cx := x + 10 + ui.width_of(u, ui.BODY, label) + 12
	clip := &menu.config.demos.clip_seconds
	for choice, i in CLIP_CHOICES {
		if ui.chip(k, cx, y, CLIP_CHOICE_NAMES[i], clip^ == choice) do clip^ = choice
		cx += ui.chip_w(k, CLIP_CHOICE_NAMES[i]) + 6
	}
	k.y = y + ui.CTRL_H + 6

	// the clip's video quality, used when a clip is rendered from its demo on demand
	current := max(int(menu.config.demos.clip_video_quality) - 1, 0)
	if picked := ui.select_box(k, "Video quality", CLIP_VIDEO_NAMES[:], nil, current); picked >= 0 {
		menu.config.demos.clip_video_quality = res.Clip_Video_Quality(picked + 1)
	}
	y = k.y
	note := "Videos are rendered on demand from the saved demo (RENDER VIDEO, EDIT, UPLOAD); nothing is captured during play. Higher settings render sharper video and larger files; width in pixels, height follows the window's shape (1920 wide is 1080p at 16:9)."
	k.y = y + ui.text_wrap(k, ui.BODY, note, x + 2, y, w - 4, ui.FAINT) + 8
}

@(private = "file")
clips_local_header :: proc(menu: ^Menu, c: ^Clips_Page) {
	k := &menu.kit
	r := ui.row(k, 22, false)
	if !r.shown do return
	counted := "1 local clip" if len(c.local) == 1 else fmt.tprintf("%d local clips", len(c.local))
	ui.text_mid(k, ui.TINY, counted, r.x + 10, r.y + 11, ui.FAINT)
	if clips_signed_in(menu) {
		limit := clips_limit(c)
		text := fmt.tprintf("%d/%d uploaded", c.uploaded, limit)
		tw := ui.width_of(k.ui, ui.BOLD, text)
		ui.text_mid(k, ui.BOLD, text, r.x + r.w - 10 - tw, r.y + 11, ui.WARN if c.uploaded >= limit else ui.ACCENT)
	} else {
		note := "Sign in on the Gather page to upload clips."
		nw := ui.width_of(k.ui, ui.TINY, note)
		ui.text_mid(k, ui.TINY, note, r.x + r.w - 10 - nw, r.y + 11, ui.WARN)
	}
}

@(private = "file")
clips_local_row :: proc(menu: ^Menu, c: ^Clips_Page, index: int) {
	k := &menu.kit
	u := k.ui
	lc := &c.local[index]
	r := ui.row(k, LCLIP_ROW_H, true)
	if !r.shown do return
	selected := index == c.selected_local
	confirming := utils.short_string_text(&c.confirm_local) == lc.listing.name
	busy := clips_local_held(c)
	play_caption := "PLAY"
	edit_caption := "EDIT"
	delete_caption := "CONFIRM" if confirming else "DELETE"
	needs_render := !lc.has_video || !lc.has_mp4
	can_rerender := lc.has_video && lc.has_mp4 && !lc.edited
	captions: [4]string
	count := 0
	captions[count] = play_caption
	count += 1
	render_index := -1
	if needs_render || can_rerender {
		render_index = count
		captions[count] = "RENDER VIDEO" if needs_render else "RE-RENDER"
		count += 1
	}
	// EDIT is always offered: a clip without its AVI is rendered first, then opens.
	edit_index := count
	captions[count] = edit_caption
	count += 1
	delete_index := count
	captions[count] = delete_caption
	count += 1
	widths, total := clips_action_widths(k, captions[:count])
	x := r.x + r.w - 8 - total
	text_w := x - (r.x + 12) - 8

	if selected {
		ui.rrect(u, r.x + 2, r.y + 2, r.w - 4, r.h - 4, ui.RADIUS, ui.ACCENT_SOFT)
		ui.rrect(u, r.x + 4, r.y + 8, 2, r.h - 16, 1, ui.ACCENT)
	}
	if r.focused {
		ui.focus_ring(k, r.focused, r.x + 2, r.y + 2, r.w - 4, r.h - 4, ui.RADIUS)
	} else if r.hot {
		ui.rrect(u, r.x + 2, r.y + 2, r.w - 4, r.h - 4, ui.RADIUS, ui.HOVER)
	}

	ui.text_fit(k, ui.BODY, lc.listing.name, r.x + 12, r.y + 14, text_w, ui.ACCENT if selected else ui.TEXT)
	meta := clips_local_meta(lc)
	ui.text_fit(k, ui.TINY, meta, r.x + 12, r.y + 32, r.w - 24, ui.MUTED)

	action_play := ui.button_at(k, x, r.y + 4, widths[0], 20, play_caption, selected, busy)
	x += widths[0] + 5
	action_render := false
	if render_index >= 0 {
		action_render = ui.button_at(k, x, r.y + 4, widths[render_index], 20, captions[render_index], false, busy)
		x += widths[render_index] + 5
	}
	action_edit := false
	if edit_index >= 0 {
		action_edit = ui.button_at(k, x, r.y + 4, widths[edit_index], 20, edit_caption, false, busy)
		x += widths[edit_index] + 5
	}
	action_delete := ui.button_at(k, x, r.y + 4, widths[delete_index], 20, delete_caption, false, busy)

	if action_render {
		clips_request_render(c, lc.listing.name, .None, force = can_rerender)
	}
	if action_edit {
		// A clip without its AVI is rendered first, then the editor opens; one with it
		// opens at once.
		if !lc.has_video {
			clips_request_render(c, lc.listing.name, .Edit)
		} else {
			utils.short_string_set(&c.edit_name, lc.listing.name)
			c.edit_wanted = true
		}
	}
	if action_play {
		// Taken by the next clips_update: a clip with its .avi opens the windowed overlay,
		// one without keeps the full-screen replay.
		req := Clips_Play_Request{kind = .Local}
		utils.short_string_set(&req.local_name, lc.listing.name)
		title := clips_default_title(&lc.listing)
		if selected && c.title != "" do title = c.title
		utils.short_string_set(&req.local_title, title)
		utils.short_string_set(&req.local_meta, meta)
		c.play_request = req
	}
	if action_delete {
		if confirming {
			utils.short_string_set(&c.delete_local_name, lc.listing.name)
			c.delete_local_wanted = true
		} else {
			utils.short_string_set(&c.confirm_local, lc.listing.name)
			clips_set_status(c, "Press CONFIRM to delete this local clip, its video and its tracks.", true) // shown as a warning
		}
	}
	if ui.take(k, r.id, r.x, r.y, r.w, r.h) || ui.take_enter(k, r.focused) {
		if c.selected_local != index do clips_select_local(k, c, index)
	}
}

@(private = "file")
clips_local_draw :: proc(menu: ^Menu, c: ^Clips_Page) {
	k := &menu.kit
	ui.section(k, "YOUR CLIPS")
	clips_local_header(menu, c)
	// the upload's title, for the selected clip
	if typed, changed := ui.field_row(k, "Upload title", &c.title, c.title, CLIP_TITLE_MAX, "Title for the uploaded clip"); changed {
		c.title = strings.clone(typed, virtual.arena_allocator(&c.text_arena))
		c.title_edited = true
	}
	// the upload button, with why it may be off
	r := ui.row(k, 26, false)
	if r.shown {
		busy := clips_busy(c)
		signed := clips_signed_in(menu)
		limit := clips_limit(c)
		can_upload := signed && !busy && c.selected_local >= 0 && c.selected_local < len(c.local) && c.uploaded < limit
		caption := "UPLOADING..." if c.busy == .Upload else "UPLOAD SELECTED"
		uw := max(ui.width_of(k.ui, ui.BUTTON, caption) + 30, 140)
		if ui.button_at(k, r.x + r.w - uw, r.y + 2, uw, ui.CTRL_H, caption, true, !can_upload) && can_upload {
			clips_start_upload(menu, c)
		}
		note := ""
		switch {
		case !signed:                note = "Sign in on the Gather page to upload clips."
		case c.uploaded >= limit:    note = fmt.tprintf("Upload limit reached: %d/%d clips used; delete a clip below first.", c.uploaded, limit)
		case len(c.local) == 0:      note = "Save a clip in game with the clip key first."
		case c.busy == .Upload:      note = "Sending the selected clip and its voice track..."
		case busy:                   note = "Wait for the current request to finish."
		case:                        note = "The selected clip's video is rendered first if needed, then the clip and its tracks are uploaded."
		}
		if note != "" do ui.text_fit(k, ui.TINY, note, r.x + 10, r.y + 13, r.w - uw - 24, ui.WARN if (!signed || c.uploaded >= limit) else ui.MUTED)
	}
	if len(c.local) == 0 {
		empty_row := ui.row(k, 28, false)
		if empty_row.shown {
			ui.text_fit(k, ui.BODY, "No clips saved yet. In an online game press the clip key (F5 by default) to save the last seconds here with the voice that was being heard; RENDER VIDEO makes its video on demand.", empty_row.x + 10, empty_row.y + 14, empty_row.w - 20, ui.MUTED)
		}
	} else {
		for i in 0 ..< len(c.local) do clips_local_row(menu, c, i)
	}
	if status := utils.short_string_text(&c.status); status != "" {
		status_row := ui.row(k, 22, false)
		if status_row.shown do ui.text_fit(k, ui.BODY, status, status_row.x + 10, status_row.y + 11, status_row.w - 20, ui.WARN if c.status_error else ui.GOOD)
	}
}

@(private = "file")
clips_community_row :: proc(menu: ^Menu, c: ^Clips_Page, clip: ^Clips_Info) {
	k := &menu.kit
	r := ui.row(k, LCLIP_ROW_H, false)
	if !r.shown do return
	// the first line's room for the title is what the action buttons don't take
	captions: [3]string
	count := 1
	captions[0] = "PLAY"
	if !clip.mine {
		captions[count] = "REPORTED" if clip.reported else "REPORT"
		count += 1
	} else {
		captions[count] = "DELETE"
		count += 1
	}
	_, buttons_w := clips_action_widths(k, captions[:count])
	action := clips_clip_buttons(menu, c, clip, r.x + r.w - 8, r.y + 4)
	ui.text_fit(k, ui.BOLD, utils.short_string_text(&clip.title), r.x + 12, r.y + 14, r.w - 24 - buttons_w - 8, ui.TEXT)
	meta := fmt.tprintf("by %s  ·  %s  ·  %s  ·  %s",
		utils.short_string_text(&clip.author), utils.short_string_text(&clip.map_name),
		clips_duration_text(clip.duration_seconds), clips_date_text(clip.created_at))
	if media := clips_media_text(clip.has_voice, clip.has_source, clip.has_game_audio); media != "" {
		meta = fmt.tprintf("%s  ·  %s", meta, media)
	}
	if clip.reported do meta = fmt.tprintf("%s  ·  reported", meta)
	ui.text_fit(k, ui.TINY, meta, r.x + 12, r.y + 32, r.w - 24, ui.MUTED)
	clips_do_action(menu, c, clip, action)
}

@(private = "file")
clips_community_draw :: proc(menu: ^Menu, c: ^Clips_Page) {
	k := &menu.kit
	ui.section(k, "COMMUNITY CLIPS")
	r := ui.row(k, 24, false)
	if r.shown {
		refreshing := c.busy == .Refresh
		busy := clips_busy(c)
		caption := "REFRESHING..." if refreshing else "REFRESH"
		bw := max(ui.width_of(k.ui, ui.BUTTON, caption) + 24, 92)
		if ui.button_at(k, r.x + r.w - bw, r.y + 1, bw, ui.CTRL_H, caption, false, busy) && !busy {
			c.list_wanted = true
			clips_set_status(c, "Refreshing the community's clips...", false)
		}
		left := ""
		if clips_signed_in(menu) {
			left = fmt.tprintf("Signed in as %s  ·  %d/%d uploaded", menu.config.account.username, c.uploaded, clips_limit(c))
		} else {
			left = "Anyone can play and report clips. Sign in to upload and delete your own."
		}
		ui.text_fit(k, ui.TINY, left, r.x + 10, r.y + 12, r.w - bw - 24, ui.MUTED)
	}
	if c.community_status == .Failed {
		error_row := ui.row(k, 22, false)
		if error_row.shown do ui.text_fit(k, ui.BODY, utils.short_string_text(&c.community_error), error_row.x + 10, error_row.y + 11, error_row.w - 20, ui.WARN)
	}
	if c.community_status == .Loading && len(c.clips) == 0 {
		loading_row := ui.row(k, 26, false)
		if loading_row.shown do ui.text_fit(k, ui.BODY, "Loading the community's clips...", loading_row.x + 10, loading_row.y + 13, loading_row.w - 20, ui.MUTED)
		return
	}
	if len(c.clips) == 0 {
		empty_row := ui.row(k, 26, false)
		if empty_row.shown && c.community_status == .Ready {
			ui.text_fit(k, ui.BODY, "No clips uploaded yet. Be the first: save one in game and upload it above.", empty_row.x + 10, empty_row.y + 13, empty_row.w - 20, ui.MUTED)
		}
		return
	}
	for &clip in c.clips do clips_community_row(menu, c, &clip)
}

page_clips :: proc(menu: ^Menu) {
	k := &menu.kit
	c := &clips_page
	// the featured clip of the week, or what there is to say before it has arrived
	if c.featured_set {
		clips_featured_draw(menu, c)
	} else {
		r := ui.row(k, 34, false)
		if r.shown {
			text := "Loading the clip of the week..."
			if c.community_status == .Failed do text = "The clip of the week couldn't be loaded."
			else if c.community_status == .Ready do text = "No clip of the week yet. Upload one to claim it."
			ui.text_mid(k, ui.BODY, text, r.x + 10, r.y + 17, ui.MUTED)
		}
	}
	ui.gap(k, 2)
	clips_recording_draw(menu)
	ui.gap(k, 6)
	clips_local_draw(menu, c)
	ui.gap(k, 6)
	clips_community_draw(menu, c)
}
