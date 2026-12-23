package menu

// The Clips page: the clips saved here in demos/ (the clip key's `clip_*.srdm` with the
// voice track beside them), their upload to the website, and the community's clips with
// the clip of the week. A local clip plays through the same Play_Demo request the Demos
// page uses (its .wav is played in step by match.clip_playback); a community clip is
// fetched into demos/ as community_<id>.srdm (and .wav) and then played. Uploads,
// reports, deletes and the clip list itself go to the platform's /api/clips endpoints on
// a thread of their own, so a frame never waits on the website.
//
//   menu/clips.odin   this: the page, its state, and the platform's requests
//
// The page is drawn as rows of the menu's scrolling column; one request runs at a time,
// started by opening the page or by an action, and its answer is taken in clips_update.

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:time/timezone"

import "../../../core/http"
import sim "../../../core/game"
import "../../../core/utils"
import "../demo"
import "../ui"

CLIPS_LIMIT :: 50
CLIPS_PER_PLAYER :: 3 // the platform's maximum, if the API doesn't say
CLIP_TITLE_MAX :: 80 // characters the website takes
CLIP_DEMO_MAX_BYTES :: 6 << 20
CLIP_VOICE_MAX_BYTES :: 8 << 20
CLIP_GAME_AUDIO_MAX_BYTES :: 10 << 20 // the platform's game WAV cap
CLIPS_VIDEO_MAX_BYTES :: 32 << 20 // the platform's decoded MJPEG AVI cap
CLIPS_REQUEST_MAX_BYTES :: 64 << 20 // the platform's whole JSON request cap
CLIPS_WEEK_MAX :: 16
LCLIP_ROW_H :: 44
CLIP_CARD_H :: 96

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
	has_voice:        bool,
	has_video:        bool,
	mine:             bool,
	reported:         bool,
}

// One clip saved in demos/: its listing, and whether its voice track and video are
// beside it.
Clips_Local :: struct {
	listing:   demo.Listing,
	has_voice: bool,
	has_video: bool,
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
}

@(private = "file")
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
	has_voice:        bool   `json:"has_voice"`,
	has_video:        bool   `json:"has_video"`,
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
	Download,
}

@(private = "file")
Clips_Fetch :: struct {
	thread:  ^thread.Thread,
	done:    bool, // atomic: the thread's work is over, and what follows may be read
	kind:    Clips_Fetch_Kind,
	// JSON requests
	method:    string, // a literal, not freed
	url:       string,
	body:      string,
	token:     string,
	reply:     []u8,
	status:    int,
	ok:        bool,
	// binary downloads
	demo_url:  string,
	voice_url: string,
	has_voice: bool,
	demo:      []u8,
	voice:     []u8,
	demo_ok:   bool,
	voice_ok:  bool,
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
	case .Download:
		f.demo, f.demo_ok = http.get(f.demo_url, AGENT, context.allocator)
		if f.has_voice && f.voice_url != "" {
			f.voice, f.voice_ok = http.get(f.voice_url, AGENT, context.allocator)
		}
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
	if len(f.demo_url) > 0 do delete(f.demo_url)
	if len(f.voice_url) > 0 do delete(f.voice_url)
	if len(f.demo) > 0 do delete(f.demo)
	if len(f.voice) > 0 do delete(f.voice)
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

@(private = "file")
clips_set_status :: proc(c: ^Clips_Page, text: string, is_error := false) {
	utils.short_string_set(&c.status, text)
	c.status_error = is_error
}

@(private = "file")
clips_set_error :: proc(c: ^Clips_Page, text: string) {
	clips_set_status(c, text, true)
}

@(private = "file")
clips_signed_in :: proc(menu: ^Menu) -> bool {
	return menu.config.account.token != ""
}

@(private = "file")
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
@(private = "file")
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

@(private = "file")
clips_info_from_wire :: proc(info: ^Clips_Info, wire: Clips_Wire_Clip) {
	info^ = {
		id               = wire.id,
		account_id       = wire.account_id,
		duration_seconds = wire.duration_seconds,
		created_at       = wire.created_at,
		demo_size        = wire.demo_size,
		voice_size       = wire.voice_size,
		video_size       = wire.video_size,
		has_voice        = wire.has_voice,
		has_video        = wire.has_video,
		mine             = wire.mine,
		reported         = wire.reported,
	}
	utils.short_string_set(&info.title, wire.title)
	utils.short_string_set(&info.author, wire.author)
	utils.short_string_set(&info.map_name, wire.map_name)
	utils.short_string_set(&info.week, wire.week)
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

@(private = "file")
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
@(private = "file")
clips_select_local :: proc(k: ^ui.Kit, c: ^Clips_Page, index: int) {
	if index < 0 || index >= len(c.local) do return
	c.selected_local = index
	c.title_edited = false
	c.confirm_local = {}
	clips_set_title(c, clips_default_title(&c.local[index].listing))
	if k != nil do ui.edit_stop(k) // a title being typed makes way for the new default
}

// The clips saved in demos/: `clip_*.srdm` only, newest first, with whether each has
// its WAV voice track and its AVI video beside it.
@(private = "file")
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
			listing = l,
			has_voice = utils.file_exists(demo.wav_path(l.name)),
			has_video = utils.file_exists(demo.avi_path(l.name)),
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

// The local clip's files gone: its demo, its voice track and its video, if any.
@(private = "file")
clips_delete_local_files :: proc(name: string) -> bool {
	ok := true
	if err := os.remove(demo.demo_path(name)); err != nil do ok = false
	_ = os.remove(demo.wav_path(name))
	_ = os.remove(demo.avi_path(name))
	_ = os.remove(demo.game_audio_path(name))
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
	// demo it starts (0 for a clip no longer than the video)
	video_b64 := ""
	defer if len(video_b64) > 0 do delete(video_b64)
	video_start: i32 = 0
	if avi_data, aerr := os.read_entire_file(demo.avi_path(lc.listing.name), context.allocator); aerr == nil {
		defer delete(avi_data)
		if len(avi_data) > 0 {
			if len(avi_data) > CLIPS_VIDEO_MAX_BYTES do return "", false, fmt.tprintf("That clip's video is too large to upload: %d KiB, the limit is %d KiB.", len(avi_data) / 1024, CLIPS_VIDEO_MAX_BYTES / 1024)
			frames, rate, scale, avi_ok := clips_avi_info(avi_data)
			if !avi_ok do return "", false, "That clip's .avi video couldn't be read; the clip needs its demo and voice only, or record it again."
			video_b64 = base64.encode(avi_data, allocator = context.allocator)
			if video_b64 == "" do return "", false, "The client couldn't encode the clip's video."
			video_start = clips_video_start_ms(lc.listing.header.ticks, frames, rate, scale)
		}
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
	if len(raw) > CLIPS_REQUEST_MAX_BYTES do return "", false, "The clip is too large to upload in one request (the website takes 64 MiB). Try a shorter clip length."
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
		clips_set_error(c, fmt.tprintf("You already have %d clips uploaded (the limit is %d); delete one in the community list first.", c.uploaded, limit))
		return
	}
	base := clips_platform_url(menu)
	if base == "" {
		clips_set_error(c, "Set the account website on the Gather page first.")
		return
	}
	lc := &c.local[c.selected_local]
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

@(private = "file")
clips_download_url :: proc(base: string, id: i64, leaf: string) -> string {
	return strings.concatenate({base, fmt.tprintf("/api/clips/%d/%s", id, leaf)}, context.temp_allocator)
}

@(private = "file")
clips_start_download :: proc(menu: ^Menu, c: ^Clips_Page, clip: ^Clips_Info) {
	base := clips_platform_url(menu)
	if base == "" {
		clips_set_error(c, "Set the account website on the Gather page first.")
		return
	}
	f := clips_fetch_new(.Download, "", "", "", "")
	f.clip_id = clip.id
	utils.short_string_set(&f.clip_title, utils.short_string_text(&clip.title))
	utils.short_string_set(&f.clip_author, utils.short_string_text(&clip.author))
	f.has_voice = clip.has_voice
	f.demo_url = strings.clone(clips_download_url(base, clip.id, "demo"))
	if clip.has_voice do f.voice_url = strings.clone(clips_download_url(base, clip.id, "voice"))
	if !clips_fetch_go(c, f) {
		clips_set_error(c, "The download couldn't be started.")
		return
	}
	c.busy = .Download
	c.busy_id = clip.id
	clips_set_status(c, fmt.tprintf("Downloading \"%s\"...", utils.short_string_text(&clip.title)), false)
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
clips_take_download :: proc(c: ^Clips_Page, f: ^Clips_Fetch) {
	title := utils.short_string_text(&f.clip_title)
	if !f.demo_ok || len(f.demo) == 0 {
		clips_set_error(c, fmt.tprintf("Could not download \"%s\" from the website.", title))
		return
	}
	_ = os.make_directory_all(demo.DEMOS_DIR)
	if !utils.write_file(demo.demo_path(fmt.tprintf("community_%d", f.clip_id)), f.demo) {
		clips_set_error(c, "The clip downloaded, but the client couldn't save it into demos/.")
		return
	}
	name := fmt.tprintf("community_%d", f.clip_id)
	voice_failed := false
	if f.has_voice && f.voice_ok && len(f.voice) > 0 {
		if !utils.write_file(demo.wav_path(name), f.voice) {
			voice_failed = true
		}
	} else if f.has_voice {
		voice_failed = true
	}
	if voice_failed {
		// don't let an older download's voice play under this one
		_ = os.remove(demo.wav_path(name))
		clips_set_error(c, fmt.tprintf("The voice track of \"%s\" couldn't be downloaded; playing the demo silent.", title))
	}
	utils.short_string_set(&c.play_name, name)
	c.play_wanted = true
	if !voice_failed do clips_set_status(c, fmt.tprintf("Playing \"%s\".", title), false)
}

@(private = "file")
clips_take :: proc(k: ^ui.Kit, c: ^Clips_Page, f: ^Clips_Fetch) {
	_ = k
	switch f.kind {
	case .List:     clips_take_list(c, f)
	case .Upload:   clips_take_upload(c, f)
	case .Report:   clips_take_report(c, f)
	case .Delete:   clips_take_delete(c, f)
	case .Download: clips_take_download(c, f)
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
// clip) has come, the featured clip is downloaded and played at once.
clips_play_featured :: proc() {
	clips_page.play_featured_wanted = true
}

// Each frame: a finished request taken, a requested demo played, and on the page the
// local list read and the community's list asked for. No request is made off the page or
// without a reason.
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
	if c.fetch == nil && c.list_wanted {
		c.list_wanted = false
		clips_start_list(menu, c)
	}
	if c.play_featured_wanted && c.fetch == nil && c.busy == .None && c.featured_set {
		c.play_featured_wanted = false
		clips_start_download(menu, c, &c.featured)
	}
}

// ---------------------------------------------------------------------------------
// The page

@(private = "file")
clips_action_widths :: proc(k: ^ui.Kit, captions: []string) -> (widths: [3]f32, total: f32) {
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
	case .Play:   clips_start_download(menu, c, clip)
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
	meta := fmt.tprintf("by %s  ·  %s  ·  %s  ·  %s%s%s",
		utils.short_string_text(&clip.author), utils.short_string_text(&clip.map_name),
		clips_duration_text(clip.duration_seconds), clips_date_text(clip.created_at),
		"  ·  voice" if clip.has_voice else "",
		"  ·  video" if clip.has_video else "")
	ui.text_fit(k, ui.BODY, meta, r.x + 14, r.y + 56, r.w - 28, ui.MUTED)
	action := clips_clip_buttons(menu, c, clip, r.x + r.w - 14, r.y + 68, primary_play = true)
	clips_do_action(menu, c, clip, action)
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
	delete_caption := "CONFIRM" if confirming else "DELETE"
	widths, total := clips_action_widths(k, {play_caption, delete_caption})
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
	media := "none"
	if lc.has_voice && lc.has_video do media = "voice · video"
	else if lc.has_voice do media = "voice"
	else if lc.has_video do media = "video"
	meta := fmt.tprintf("%s  ·  %s  ·  %s  ·  %s",
		utils.short_string_text(&lc.listing.header.map_name), demo.ticks_text(lc.listing.header.ticks),
		lc.listing.recorded, media)
	ui.text_fit(k, ui.TINY, meta, r.x + 12, r.y + 32, r.w - 24, ui.MUTED)

	action_play := ui.button_at(k, x, r.y + 4, widths[0], 20, play_caption, selected, busy)
	x += widths[0] + 5
	action_delete := ui.button_at(k, x, r.y + 4, widths[1], 20, delete_caption, false, busy)

	if action_play {
		utils.short_string_set(&c.play_name, lc.listing.name)
		c.play_wanted = true
	}
	if action_delete {
		if confirming {
			utils.short_string_set(&c.delete_local_name, lc.listing.name)
			c.delete_local_wanted = true
		} else {
			utils.short_string_set(&c.confirm_local, lc.listing.name)
			clips_set_status(c, "Press CONFIRM to delete this local clip and its voice track.", true) // shown as a warning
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
		case c.uploaded >= limit:    note = fmt.tprintf("You have %d/%d clips uploaded; delete one below first.", c.uploaded, limit)
		case len(c.local) == 0:      note = "Save a clip in game with the clip key first."
		case c.busy == .Upload:      note = "Sending the selected clip and its voice track..."
		case busy:                   note = "Wait for the current request to finish."
		case:                        note = "The selected clip and its voice track are uploaded to the website."
		}
		if note != "" do ui.text_fit(k, ui.TINY, note, r.x + 10, r.y + 13, r.w - uw - 24, ui.WARN if (!signed || c.uploaded >= limit) else ui.MUTED)
	}
	if len(c.local) == 0 {
		empty_row := ui.row(k, 28, false)
		if empty_row.shown {
			ui.text_fit(k, ui.BODY, "No clips saved yet. In an online game press the clip key (F5 by default) to save the last seconds here, with the voice that was being heard and the screen video.", empty_row.x + 10, empty_row.y + 14, empty_row.w - 20, ui.MUTED)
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
	meta := fmt.tprintf("by %s  ·  %s  ·  %s  ·  %s%s%s%s",
		utils.short_string_text(&clip.author), utils.short_string_text(&clip.map_name),
		clips_duration_text(clip.duration_seconds), clips_date_text(clip.created_at),
		"  ·  voice" if clip.has_voice else "",
		"  ·  video" if clip.has_video else "",
		"  ·  reported" if clip.reported else "")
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
		caption := "REFRESHING..." if refreshing else "REFRESH"
		bw := max(ui.width_of(k.ui, ui.BUTTON, caption) + 24, 92)
		if ui.button_at(k, r.x + r.w - bw, r.y + 1, bw, ui.CTRL_H, caption, false, refreshing) && !refreshing {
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
	clips_local_draw(menu, c)
	ui.gap(k, 6)
	clips_community_draw(menu, c)
}
