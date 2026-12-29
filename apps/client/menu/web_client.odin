package menu

// The menu's side of the Soldat Reloaded website: one request on a thread of its own, so
// a slow or unreachable website never holds a frame, and the shapes the news, clips and
// leaderboards API answers with, plus the small formatting helpers the pages draw them
// with. The pages keep what came back (menu/news.odin, menu/ladder.odin).
//
//   menu/web_client.odin  this: the request, the API's shapes, the formatting helpers
//   menu/news.odin        the News page, the clip-of-the-week popup
//   menu/ladder.odin      the Leaderboards page and a player's profile

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:unicode/utf8"

import rl "vendor:raylib"

import "../../../core/http"
import "../ui"

// ---------------------------------------------------------------------------------
// One request on a thread of its own

// A request in flight: started by the page, polled each frame, and taken once when it
// is done. `done` is atomic; everything else is written by the thread before it stores
// `done`, and read by the main thread only after it sees `done`.
Site_Fetch :: struct {
	thread: ^thread.Thread,
	done:   bool, // atomic
	method: string,
	url:    string,
	body:   string, // a JSON body for POST, or empty
	token:  string,
	reply:  []u8,
	status: int,
	ok:     bool,
}

// Sends `method` to `url` (with the bearer `token`, when it isn't empty) on a thread of
// its own. False when the thread couldn't be started; a request already in flight is
// left alone.
site_fetch_start :: proc(f: ^Site_Fetch, method, url, token: string) -> bool {
	return site_fetch_start_body(f, method, url, "", token)
}

// As site_fetch_start, with `body` sent as the request's JSON body (empty for none):
// what POST and DELETE use.
site_fetch_start_body :: proc(f: ^Site_Fetch, method, url, body, token: string) -> bool {
	if f.thread != nil do return false
	f.method = strings.clone(method)
	f.url = strings.clone(url)
	f.body = strings.clone(body)
	f.token = strings.clone(token)
	f.reply = nil
	f.status = 0
	f.ok = false
	sync.atomic_store(&f.done, false)
	f.thread = thread.create_and_start_with_data(f, proc(data: rawptr) {
		f := (^Site_Fetch)(data)
		f.reply, f.status, f.ok = http.request_json(f.method, f.url, f.body, f.token, AGENT, context.allocator)
		sync.atomic_store(&f.done, true)
	})
	if f.thread == nil {
		delete(f.method)
		delete(f.url)
		delete(f.body)
		delete(f.token)
		f.method, f.url, f.body, f.token = "", "", "", ""
		return false
	}
	return true
}

// Whether a request is still going.
site_fetch_busy :: proc(f: ^Site_Fetch) -> bool {
	return f.thread != nil
}

// When the request has finished: joins its thread and returns its reply (the caller
// frees it), status and whether the status was 2xx. `done` is false while it is still
// going, or when there was nothing to ask.
site_fetch_poll :: proc(f: ^Site_Fetch) -> (reply: []u8, status: int, ok, done: bool) {
	if f.thread == nil do return nil, 0, false, false
	if !sync.atomic_load(&f.done) do return nil, 0, false, false
	thread.join(f.thread)
	thread.destroy(f.thread)
	reply, status, ok = f.reply, f.status, f.ok
	delete(f.method)
	delete(f.url)
	delete(f.body)
	delete(f.token)
	f^ = {}
	return reply, status, ok, true
}

// Lets a request go, waiting for its thread to end: for the page closing. The reply is
// thrown away.
site_fetch_cancel :: proc(f: ^Site_Fetch) {
	if f.thread == nil do return
	thread.join(f.thread)
	thread.destroy(f.thread)
	delete(f.method)
	delete(f.url)
	delete(f.body)
	delete(f.token)
	delete(f.reply)
	f^ = {}
}

// The website's base address, as the config has it, without a trailing slash.
site_platform_url :: proc(menu: ^Menu) -> string {
	return strings.trim_right(strings.trim_space(menu.config.network.platform), "/")
}

// The error text a reply carries, or what to say when the website couldn't be reached
// or answered something unexpected. In the temp allocator.
site_error_text :: proc(reply: []u8, status: int) -> string {
	if status == 0 do return "The Soldat Reloaded website can't be reached right now."
	if len(reply) > 0 {
		e: Site_Error
		if json.unmarshal(reply, &e, allocator = context.temp_allocator) == nil && e.error != "" do return e.error
	}
	if status > 0 do return fmt.tprintf("The website answered %d. Try again in a moment.", status)
	return "The website's answer couldn't be read."
}

// ---------------------------------------------------------------------------------
// The platform's shapes, as its JSON has them

Site_Error :: struct {
	error: string `json:"error"`,
}

Site_Account :: struct {
	id:           i64    `json:"id"`,
	username:     string `json:"username"`,
	mmr:          int    `json:"mmr"`,
	mmr_games:    int    `json:"mmr_games"`,
	created_at:   i64    `json:"created_at"`,
	last_seen_at: i64    `json:"last_seen_at"`,
	honour:       int    `json:"honour"`,
	dishonour:    int    `json:"dishonour"`,
	honour_score: int    `json:"honour_score"`,
}

Site_Rating :: struct {
	score:          f64    `json:"score"`,
	damage_lane:    f64    `json:"damage_lane"`,
	objective_lane: f64    `json:"objective_lane"`,
	rounds:         int    `json:"rounds"`,
	mvps:           int    `json:"mvps"`,
	profile:        string `json:"profile"`,
	provisional:    bool   `json:"provisional"`,
}

Site_Stats :: struct {
	matches:        int         `json:"matches"`,
	match_wins:     int         `json:"match_wins"`,
	match_losses:   int         `json:"match_losses"`,
	match_draws:    int         `json:"match_draws"`,
	maps_played:    int         `json:"maps_played"`,
	map_wins:       int         `json:"map_wins"`,
	map_losses:     int         `json:"map_losses"`,
	map_draws:      int         `json:"map_draws"`,
	kills:          int         `json:"kills"`,
	deaths:         int         `json:"deaths"`,
	assists:        int         `json:"assists"`,
	kd_ratio:       f64         `json:"kd_ratio"`,
	win_rate:       f64         `json:"win_rate"`,
	damage_ratio:   f64         `json:"damage_ratio"`,
	headshot_ratio: f64         `json:"headshot_ratio"`,
	caps_per_map:   f64         `json:"caps_per_map"`,
	accuracy:       f64         `json:"accuracy"`,
	rating:         Site_Rating `json:"rating"`,
}

Site_Deathmatch_Stats :: struct {
	rounds:         int     `json:"rounds"`,
	kills:          int     `json:"kills"`,
	deaths:         int     `json:"deaths"`,
	wins:           int     `json:"wins"`,
	kd_ratio:       f64     `json:"kd_ratio"`,
	win_rate:       f64     `json:"win_rate"`,
	damage_ratio:   f64     `json:"damage_ratio"`,
	headshot_ratio: f64     `json:"headshot_ratio"`,
	mmr:            int     `json:"mmr"`,
}

Site_SSM_Stats :: struct {
	rounds:       int     `json:"rounds"`,
	kills:        int     `json:"kills"`,
	deaths:       int     `json:"deaths"`,
	wins:         int     `json:"wins"`,
	kd_ratio:     f64     `json:"kd_ratio"`,
	win_rate:     f64     `json:"win_rate"`,
	damage_ratio: f64     `json:"damage_ratio"`,
	mmr:          int     `json:"mmr"`,
}

// A clip as the clips API gives it (/api/news's featured_clip and the clips list).
// `has_source` is the original MJPEG AVI the in-game windowed player streams (cached as
// the clip's .avi), `has_game_audio` its game-sounds WAV (cached as .game.wav) and
// `has_voice` its voice WAV (cached as .wav); `has_video` is the website's transcoded
// MP4, which the game client doesn't play. The fields are additive: an older answer
// without them reads as false.
Site_Clip :: struct {
	id:               i64    `json:"id"`,
	title:            string `json:"title"`,
	author:           string `json:"author"`,
	account_id:       i64    `json:"account_id"`,
	map_name:         string `json:"map"`,
	duration_seconds: i64    `json:"duration_seconds"`,
	created_at:       i64    `json:"created_at"`,
	week:             string `json:"week"`,
	demo_size:        i64    `json:"demo_size"`,
	voice_size:       i64    `json:"voice_size"`,
	has_voice:        bool   `json:"has_voice"`,
	has_video:        bool   `json:"has_video"`,
	has_source:       bool   `json:"has_source"`,
	has_game_audio:   bool   `json:"has_game_audio"`,
	mine:             bool   `json:"mine"`,
	reported:         bool   `json:"reported"`,
}

// One news item: the five original fields plus who wrote it. Community items carry
// their author's name and account; official ones are the game's own news (author
// "Soldat Reloaded", official true). `mine` is true only for the bearer's own community
// items, which may be deleted from the page.
Site_News_Item :: struct {
	id:         i64    `json:"id"`,
	title:      string `json:"title"`,
	tag:        string `json:"tag"`,
	body:       string `json:"body"`,
	date:       string `json:"date"`,
	author:     string `json:"author"`,
	account_id: i64    `json:"account_id"`,
	created_at: i64    `json:"created_at"`,
	official:   bool   `json:"official"`,
	mine:       bool   `json:"mine"`,
}

// What POST /api/news sends: the three fields a player writes.
Site_News_Post :: struct {
	title: string `json:"title"`,
	tag:   string `json:"tag"`,
	body:  string `json:"body"`,
}

// What POST /api/news answers (201): the item as it was stored.
Site_News_Post_Reply :: struct {
	item: Site_News_Item `json:"item"`,
}

Site_News_Reply :: struct {
	items:         []Site_News_Item `json:"items"`,
	featured_clip: Maybe(Site_Clip) `json:"featured_clip"`,
	week:          string           `json:"week"`,
}

Site_Ladder_Entry :: struct {
	account: Site_Account `json:"account"`,
	stats:   Site_Stats   `json:"stats"`,
	is_private: bool `json:"private"`,
}

Site_Ladder_Reply :: struct {
	players: []Site_Ladder_Entry `json:"players"`,
	sort:    string             `json:"sort"`,
}

Site_List_Entry :: struct {
	account:  Site_Account `json:"account"`,
	is_private: bool       `json:"private"`,
	kills:    int          `json:"kills"`,
	deaths:   int          `json:"deaths"`,
	rounds:   int          `json:"rounds"`,
	kd_ratio: f64          `json:"kd_ratio"`,
	wins:     int          `json:"wins"`,
	win_rate: f64          `json:"win_rate"`,
	mmr:      int          `json:"mmr"`,
}

Site_List_Reply :: struct {
	entries: []Site_List_Entry `json:"entries"`,
}

Site_Profile_Reply :: struct {
	account:    Site_Account          `json:"account"`,
	is_private: bool                  `json:"private"`,
	stats:      Site_Stats            `json:"stats"`,
	deathmatch: Site_Deathmatch_Stats `json:"deathmatch"`,
	ssm:        Site_SSM_Stats        `json:"ssm"`,
}

Site_Run_Map :: struct {
	mode:     string `json:"mode"`,
	map_name: string `json:"map_name"`,
	revision: int    `json:"revision"`,
}

Site_Run_Rank :: struct {
	account:    Site_Account `json:"account"`,
	points:     int          `json:"points"`,
	gold:       int          `json:"gold"`,
	silver:     int          `json:"silver"`,
	bronze:     int          `json:"bronze"`,
	is_private: bool         `json:"private"`,
}

Site_Run_Reply :: struct {
	mode:        string          `json:"mode"`,
	maps:        []Site_Run_Map  `json:"maps"`,
	leaderboard: []Site_Run_Rank `json:"leaderboard"`,
}

// ---------------------------------------------------------------------------------
// Wrapped text: paragraphs, measured the same way they are drawn

// `para` (one line, no newlines) wrapped at `width`, drawn from `y` when `draw`; the
// height it took. A word too wide for a line of its own (a long title, a URL) is broken
// between characters rather than run off the card.
@(private = "file")
site_wrap_para :: proc(k: ^ui.Kit, style: ui.Style, para: string, x, y, width: f32, color: rl.Color, draw: bool) -> f32 {
	lh := ui.height_of(k.ui, style) + 2
	at := y
	line := ""
	rest := para
	for word in strings.fields_iterator(&rest) {
		if line != "" && ui.width_of(k.ui, style, strings.concatenate({line, " ", word}, context.temp_allocator)) > width {
			if draw do ui.text_at(k, style, line, x, at, color)
			at += lh
			line = ""
		}
		if ui.width_of(k.ui, style, word) > width {
			chunk := ""
			for r in word {
				bytes, n := utf8.encode_rune(r)
				candidate := strings.concatenate({chunk, string(bytes[:n])}, context.temp_allocator)
				if chunk != "" && ui.width_of(k.ui, style, candidate) > width {
					if draw do ui.text_at(k, style, chunk, x, at, color)
					at += lh
					chunk = string(bytes[:n])
				} else {
					chunk = candidate
				}
			}
			line = chunk
		} else {
			line = strings.concatenate({line, " " if line != "" else "", word}, context.temp_allocator)
		}
	}
	if line != "" {
		if draw do ui.text_at(k, style, line, x, at, color)
		at += lh
	}
	return at - y
}

// `text` wrapped at `width`: a newline starts a paragraph, a blank line a half-line of
// air between paragraphs. The height it took; `draw` false only measures.
@(private = "file")
site_text :: proc(k: ^ui.Kit, style: ui.Style, text: string, x, y, width: f32, color: rl.Color, draw: bool) -> f32 {
	if text == "" do return 0
	lh := ui.height_of(k.ui, style) + 2
	at := y
	rest := text
	for len(rest) > 0 {
		para := rest
		more := false
		if cut := strings.index_byte(rest, '\n'); cut >= 0 {
			para = rest[:cut]
			rest = rest[cut + 1:]
			more = true
		} else {
			rest = ""
		}
		if strings.trim_space(para) == "" {
			if more || len(para) > 0 do at += lh * 0.5
		} else {
			at += site_wrap_para(k, style, para, x, at, width, color, draw)
		}
	}
	return at - y
}

// The height `text` takes wrapped at `width` in `style`.
site_text_height :: proc(k: ^ui.Kit, style: ui.Style, text: string, width: f32) -> f32 {
	return site_text(k, style, text, 0, 0, width, {}, false)
}

// `text` wrapped and drawn at `x, y`, `width` wide; the height it took.
site_draw_text :: proc(k: ^ui.Kit, style: ui.Style, text: string, x, y, width: f32, color: rl.Color) -> f32 {
	return site_text(k, style, text, x, y, width, color, true)
}

// ---------------------------------------------------------------------------------
// Times, dates and numbers, as the pages show them (all in the temp allocator)

// Seconds since the Unix epoch, now.
site_now_unix :: proc() -> i64 {
	return i64(time.duration_seconds(time.diff(time.unix(0, 0), time.now())))
}

// The day number of a civil date (year, month, day), 1970-01-01 being 0.
@(private = "file")
site_days_from_civil :: proc(y, m, d: int) -> i64 {
	yy := i64(y) - (1 if m <= 2 else 0)
	era := (yy if yy >= 0 else yy - 399) / 400
	yoe := yy - era * 400
	mp := i64(m + 9) % 12
	doy := (153 * mp + 2) / 5 + i64(d) - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	return era * 146097 + doe - 719468
}

// The ISO 8601 week (UTC, Monday first) of a Unix time, and its ISO year: the week of
// the Thursday that falls in the same Monday-to-Sunday week. 2021-01-01 is 2020-W53;
// 2026-01-01 (a Thursday) is 2026-W01.
site_iso_week :: proc(unix_sec: i64) -> (year, week: int) {
	day := unix_sec / 86400
	if unix_sec < 0 && unix_sec % 86400 != 0 do day -= 1
	iso_weekday := int((day + 3) %% 7) + 1 // Monday 1 .. Sunday 7 (1970-01-01 was a Thursday)
	thursday := day + i64(4 - iso_weekday)
	y, _, _ := time.date(time.unix(thursday * 86400, 0))
	yday := int(thursday - site_days_from_civil(y, 1, 1))
	return y, yday / 7 + 1
}

// "YYYY-Www" for a Unix time, in the temp allocator.
site_week_text :: proc(unix_sec: i64) -> string {
	y, w := site_iso_week(unix_sec)
	return fmt.tprintf("%04d-W%02d", y, w)
}

// "YYYY-MM-DD" (UTC) for a Unix time; "" for none.
site_date_text :: proc(unix_sec: i64) -> string {
	if unix_sec <= 0 do return ""
	y, m, d := time.date(time.unix(unix_sec, 0))
	return fmt.tprintf("%04d-%02d-%02d", y, int(m), d)
}

// A clip's length as "m:ss"; "" for none.
site_duration_text :: proc(seconds: i64) -> string {
	if seconds <= 0 do return ""
	return fmt.tprintf("%d:%02d", seconds / 60, seconds % 60)
}

// A ratio, two places, as the website writes them.
site_ratio_text :: proc(v: f64) -> string {
	return fmt.tprintf("%.2f", v)
}

// A share (0 to 1), as a percentage to one place.
site_percent_text :: proc(v: f64) -> string {
	return fmt.tprintf("%.1f%%", v * 100)
}

// `text` safe in one path segment: letters, digits and - _ . ~ as they are, every other
// byte as %XX. In the temp allocator.
site_path_escape :: proc(text: string) -> string {
	hex := "0123456789ABCDEF"
	b := strings.builder_make(context.temp_allocator)
	for c in transmute([]u8)text {
		safe := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
			c == '-' || c == '_' || c == '.' || c == '~'
		if safe {
			strings.write_byte(&b, c)
		} else {
			strings.write_byte(&b, '%')
			strings.write_byte(&b, hex[c >> 4])
			strings.write_byte(&b, hex[c & 15])
		}
	}
	return strings.to_string(b)
}
