package menu

// The menu's windowed clip playback, shared by the clip-of-the-week popup (menu/news.odin)
// and the Clips tab's player overlay (menu/clips.odin):
//
//   - the cache of community clip media under demos/: a clip's source video as
//     demos/community_<id>.avi, its game sounds as .game.wav and its voice as .wav; an
//     older clip's full-screen replay as .srdm and .wav. A file already on disk is
//     reused and never downloaded again, across runs;
//   - the background downloads that fetch only the missing files, on a thread of their
//     own, and report when they are ready, failed, or one of the optional tracks failed;
//   - the one windowed Player (apps/client/clipvideo), opened on the main thread when the
//     files are ready, updated once a menu frame and drawn last in menu_draw;
//   - small helpers the popup and the overlay share: the modal input block, a button
//     that is drawn (its click is taken in the update pass), a centred note, a clock.
//
// The popup and the overlay are the only two things that use the Player, and only one
// of them is ever open, so one Player with an owner tag is enough.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"

import rl "vendor:raylib"

import "../../../core/http"
import "../../../core/utils"
import "../clipvideo"
import "../demo"
import "../ui"

// ---------------------------------------------------------------------------------
// The cache and the background downloads

// What a community clip's cached files are for: the windowed player (the source AVI with
// its game audio and voice WAVs) or the older full-screen replay (the demo with its
// voice WAV).
Clip_Media_Kind :: enum {
	Source,
	Demo,
}

// One cached file in demos/.
Clip_Media_File :: enum {
	Avi,   // community_<id>.avi: the MJPEG AVI source the windowed player plays
	Game,  // community_<id>.game.wav: the game's own sounds under the voice
	Voice, // community_<id>.wav: the voice track
	Demo,  // community_<id>.srdm: the demo for the full-screen replay
}

Clip_Media_Flags :: bit_set[Clip_Media_File]

// What a waiter learns about a clip's media: the download is still going, the files are
// ready (with a warning when an optional track failed), or it failed.
Clip_Media_State :: enum {
	None, // no download for it and a required file is still missing
	Loading,
	Ready,
	Failed,
}

Clip_Media_Result :: struct {
	state:   Clip_Media_State,
	error:   utils.Short_String(240),
	warning: utils.Short_String(160),
}

// The cache name of community clip `id`: the stem of every file it keeps in demos/.
clip_community_name :: proc(id: i64) -> string {
	return fmt.tprintf("community_%d", id)
}

// Where one of a community clip's cached files lives in demos/.
clip_media_path :: proc(name: string, file: Clip_Media_File) -> string {
	switch file {
	case .Avi:   return demo.avi_path(name)
	case .Game:  return demo.game_audio_path(name)
	case .Voice: return demo.wav_path(name)
	case .Demo:  return demo.demo_path(name)
	}
	return ""
}

// Which files a clip still needs from the website, so that only those are downloaded and
// a file already in demos/ is reused. The video source (the AVI, or the demo for an older
// clip) is required; the voice and game audio are only wanted when the clip has them.
clip_media_missing :: proc(name: string, kind: Clip_Media_Kind, has_voice, has_game: bool) -> Clip_Media_Flags {
	missing: Clip_Media_Flags
	switch kind {
	case .Source:
		if !utils.file_exists(clip_media_path(name, .Avi)) do missing |= {.Avi}
		if has_game && !utils.file_exists(clip_media_path(name, .Game)) do missing |= {.Game}
		if has_voice && !utils.file_exists(clip_media_path(name, .Voice)) do missing |= {.Voice}
	case .Demo:
		if !utils.file_exists(clip_media_path(name, .Demo)) do missing |= {.Demo}
		if has_voice && !utils.file_exists(clip_media_path(name, .Voice)) do missing |= {.Voice}
	}
	return missing
}

// The cached source video, game audio and voice of a community clip removed, so a RETRY
// after the player couldn't open a cached file downloads them afresh. The demo is not
// touched (it is the full-screen fallback).
clip_media_forget_source :: proc(name: string) {
	_ = os.remove(demo.avi_path(name))
	_ = os.remove(demo.wav_path(name))
	_ = os.remove(demo.game_audio_path(name))
}

// One download on its thread: the missing files of one community clip. The main thread
// creates it, polls it and frees it; the thread only touches the fields below `done` and
// the files in demos/.
Clip_Media_Job :: struct {
	thread:       ^thread.Thread,
	done:         bool, // atomic: set after everything below is written
	name:         string, // "community_<id>", owned
	kind:         Clip_Media_Kind,
	base:         string, // the website's address, owned
	clip_id:      i64,
	title:        utils.Short_String(240),
	job_id:       u64, // keeps the .part name of a download unique
	want:         Clip_Media_Flags,
	// The files to fetch, ready for the thread (owned; empty when not wanted).
	url_avi, url_game, url_voice, url_demo:     string,
	path_avi, path_game, path_voice, path_demo: string,
	// What failed: the video source is required, the voice and game audio optional.
	demo_failed, avi_failed, voice_failed, game_failed: bool,
	claimed: bool, // main thread: a waiter polled it this frame
}

@(private = "file")
clip_media_jobs: [dynamic]^Clip_Media_Job
@(private = "file")
clip_media_jobs_ready: bool
@(private = "file")
clip_media_next_id: u64

// The file at `path` fetched from `url`, unless it is already there. It is written whole
// to a .part file and renamed into place, so a failed or interrupted download never
// leaves a half file at the cache path.
@(private = "file")
clip_media_fetch :: proc(url, path: string, job_id: u64) -> bool {
	if utils.file_exists(path) do return true
	body, ok := http.get(url, AGENT, context.allocator)
	if !ok || len(body) == 0 {
		if body != nil do delete(body)
		return false
	}
	defer delete(body)
	part_buf: [768]u8
	part := fmt.bprintf(part_buf[:], "%s.%d.part", path, job_id)
	if err := os.write_entire_file(part, body); err != nil {
		_ = os.remove(part)
		return false
	}
	if err := os.rename(part, path); err != nil {
		_ = os.remove(part)
		return utils.file_exists(path)
	}
	return true
}

@(private = "file")
clip_media_fetch_file :: proc(j: ^Clip_Media_Job, file: Clip_Media_File) -> bool {
	url, path: string
	switch file {
	case .Avi:   url, path = j.url_avi, j.path_avi
	case .Game:  url, path = j.url_game, j.path_game
	case .Voice: url, path = j.url_voice, j.path_voice
	case .Demo:  url, path = j.url_demo, j.path_demo
	}
	if url == "" || path == "" do return false
	return clip_media_fetch(url, path, j.job_id)
}

@(private = "file")
clip_media_job_run :: proc(data: rawptr) {
	j := (^Clip_Media_Job)(data)
	defer sync.atomic_store(&j.done, true)
	// The video source first: without it there is nothing to play. The voice and game
	// audio are optional, so a failed one only costs that track.
	if .Demo in j.want {
		if !clip_media_fetch_file(j, .Demo) {
			j.demo_failed = true
			return
		}
	}
	if .Avi in j.want {
		if !clip_media_fetch_file(j, .Avi) {
			j.avi_failed = true
			return
		}
	}
	if .Voice in j.want do j.voice_failed = !clip_media_fetch_file(j, .Voice)
	if .Game in j.want do j.game_failed = !clip_media_fetch_file(j, .Game)
}

@(private = "file")
clip_media_job_free :: proc(j: ^Clip_Media_Job) {
	if j.thread != nil {
		thread.join(j.thread)
		thread.destroy(j.thread)
	}
	delete(j.name)
	delete(j.base)
	if len(j.url_avi) > 0 do delete(j.url_avi)
	if len(j.url_game) > 0 do delete(j.url_game)
	if len(j.url_voice) > 0 do delete(j.url_voice)
	if len(j.url_demo) > 0 do delete(j.url_demo)
	if len(j.path_avi) > 0 do delete(j.path_avi)
	if len(j.path_game) > 0 do delete(j.path_game)
	if len(j.path_voice) > 0 do delete(j.path_voice)
	if len(j.path_demo) > 0 do delete(j.path_demo)
	free(j)
}

// Starts fetching a community clip's missing files, or joins the download already on
// its way for it. True when there is nothing left to fetch (cached) or a job is running;
// false when the website isn't configured or the thread couldn't be started.
clip_media_start :: proc(menu: ^Menu, name: string, kind: Clip_Media_Kind, has_voice, has_game: bool, clip_id: i64, title: string) -> bool {
	if !clip_media_jobs_ready {
		clip_media_jobs = make([dynamic]^Clip_Media_Job)
		clip_media_jobs_ready = true
	}
	for j in clip_media_jobs {
		if j.name == name && j.kind == kind do return true // already downloading, or done and waiting to be taken
	}
	missing := clip_media_missing(name, kind, has_voice, has_game)
	if missing == {} do return true
	base := clips_platform_url(menu)
	if base == "" do return false
	_ = os.make_directory_all(demo.DEMOS_DIR)

	clip_media_next_id += 1
	j := new(Clip_Media_Job)
	j.name = strings.clone(name)
	j.kind = kind
	j.base = strings.clone(base)
	j.clip_id = clip_id
	j.job_id = clip_media_next_id
	j.want = missing
	utils.short_string_set(&j.title, title)
	set :: proc(j: ^Clip_Media_Job, file: Clip_Media_File, base: string, id: i64, name, url_leaf: string) {
		path := strings.clone(clip_media_path(name, file))
		url := strings.clone(clips_download_url(base, id, url_leaf))
		switch file {
		case .Avi:   j.path_avi, j.url_avi = path, url
		case .Game:  j.path_game, j.url_game = path, url
		case .Voice: j.path_voice, j.url_voice = path, url
		case .Demo:  j.path_demo, j.url_demo = path, url
		}
	}
	if .Avi in missing do set(j, .Avi, base, clip_id, name, "source")
	if .Demo in missing do set(j, .Demo, base, clip_id, name, "demo")
	if .Voice in missing do set(j, .Voice, base, clip_id, name, "voice")
	if .Game in missing do set(j, .Game, base, clip_id, name, "game")

	j.thread = thread.create_and_start_with_data(j, clip_media_job_run)
	if j.thread == nil {
		clip_media_job_free(j)
		return false
	}
	append(&clip_media_jobs, j)
	return true
}

// The state of a clip's media after polling: Loading while a job is on its way (the job
// is claimed, so the end of the frame keeps it), Ready when the files are all there (with
// a warning when an optional track failed), Failed when the video source couldn't be
// fetched, or None when there is no job and a required file is still missing. A finished
// job is taken and freed here.
clip_media_poll :: proc(name: string, kind: Clip_Media_Kind, has_voice, has_game: bool) -> (res: Clip_Media_Result) {
	if !clip_media_jobs_ready do return
	for j, i in clip_media_jobs {
		if j.name != name || j.kind != kind do continue
		if !sync.atomic_load(&j.done) {
			j.claimed = true
			res.state = .Loading
			return
		}
		j.claimed = true
		if j.demo_failed || j.avi_failed {
			res.state = .Failed
			title := utils.short_string_text(&j.title)
			if title == "" do title = name
			utils.short_string_set(&res.error, fmt.tprintf("Could not download \"%s\" from the website. Check your connection and try again.", title))
		} else {
			res.state = .Ready
			switch {
			case j.voice_failed && j.game_failed:
				utils.short_string_set(&res.warning, "The voice and game audio couldn't be downloaded; playing this clip silent.")
			case j.voice_failed:
				utils.short_string_set(&res.warning, "The voice track couldn't be downloaded; playing this clip without it.")
			case j.game_failed:
				utils.short_string_set(&res.warning, "The game audio couldn't be downloaded; playing this clip without it.")
			}
		}
		ordered_remove(&clip_media_jobs, i)
		clip_media_job_free(j)
		return
	}
	if clip_media_missing(name, kind, has_voice, has_game) == {} {
		res.state = .Ready
		return
	}
	res.state = .None
	return
}

// Whether a download for `name` is still on its way.
clip_media_busy :: proc(name: string, kind: Clip_Media_Kind) -> bool {
	if !clip_media_jobs_ready do return false
	for j in clip_media_jobs {
		if j.name == name && j.kind == kind && !sync.atomic_load(&j.done) do return true
	}
	return false
}

// The end of a menu frame: a finished job nobody waited for this frame is let go (the
// files it wrote stay cached, and a later play finds them); downloads still going are
// kept for the next frame, their claim cleared.
clip_media_end_frame :: proc() {
	if !clip_media_jobs_ready do return
	for i := len(clip_media_jobs) - 1; i >= 0; i -= 1 {
		j := clip_media_jobs[i]
		if sync.atomic_load(&j.done) && !j.claimed {
			ordered_remove(&clip_media_jobs, i)
			clip_media_job_free(j)
		} else {
			j.claimed = false
		}
	}
}

// ---------------------------------------------------------------------------------
// The one windowed Player

// How a modal's windowed player is doing: still fetching/opening, playing (or paused or
// ended, which the Player's own calls tell), or showing an error with a way to retry.
Clip_Play_State :: enum {
	Loading,
	Playing,
	Error,
}

Clip_Player_Owner :: enum {
	None,
	Popup,
	Overlay,
	Editor,
}

@(private = "file")
clip_player: struct {
	p:     clipvideo.Player,
	owner: Clip_Player_Owner,
	open:  bool,
}

// Opens the windowed player on a clip's files, closing whatever was open before.
// `name` is the demo stem in demos/ (a local clip's name, or community_<id>); for a
// community clip the voice and game audio are used only when the clip has them and the
// cached file is there, while for a local clip the .wav and .game.wav beside its .avi
// are used whenever they exist. False when the AVI can't be opened; the player is left
// closed.
clip_player_open :: proc(owner: Clip_Player_Owner, name: string, is_local, has_voice, has_game: bool) -> bool {
	clip_player_close()
	avi_path := demo.avi_path(name)
	voice_path, game_path := "", ""
	if is_local {
		if utils.file_exists(demo.wav_path(name)) do voice_path = demo.wav_path(name)
		if utils.file_exists(demo.game_audio_path(name)) do game_path = demo.game_audio_path(name)
	} else {
		if has_voice && utils.file_exists(demo.wav_path(name)) do voice_path = demo.wav_path(name)
		if has_game && utils.file_exists(demo.game_audio_path(name)) do game_path = demo.game_audio_path(name)
	}
	if !clipvideo.player_open(&clip_player.p, avi_path, voice_path, game_path) do return false
	clip_player.open = true
	clip_player.owner = owner
	return true
}

// Closes the player and stops its audio; safe when nothing is open.
clip_player_close :: proc() {
	clipvideo.player_close(&clip_player.p)
	clip_player.open = false
	clip_player.owner = .None
}

// Closes the player only when `owner`'s modal had opened it.
clip_player_close_owner :: proc(owner: Clip_Player_Owner) {
	if clip_player.open && clip_player.owner == owner do clip_player_close()
}

clip_player_is_open :: proc() -> bool {
	return clip_player.open
}

clip_player_owner :: proc() -> Clip_Player_Owner {
	return clip_player.owner
}

clip_player_update :: proc() {
	if clip_player.open do clipvideo.player_update(&clip_player.p)
}

// Pauses/resumes the clip, or starts it again when it has ended.
clip_player_toggle :: proc() {
	if clip_player.open do clipvideo.player_toggle_pause(&clip_player.p)
}

clip_player_playing :: proc() -> bool {
	return clip_player.open && clipvideo.player_playing(&clip_player.p)
}

clip_player_ended :: proc() -> bool {
	if !clip_player.open do return false
	duration := clipvideo.player_duration(&clip_player.p)
	return duration > 0 && clipvideo.player_position(&clip_player.p) >= duration
}

clip_player_position :: proc() -> f32 {
	if !clip_player.open do return 0
	return clipvideo.player_position(&clip_player.p)
}

clip_player_duration :: proc() -> f32 {
	if !clip_player.open do return 0
	return clipvideo.player_duration(&clip_player.p)
}

clip_player_draw :: proc(rect_pixels: rl.Rectangle) {
	if clip_player.open do clipvideo.player_draw(&clip_player.p, rect_pixels)
}

// ---------------------------------------------------------------------------------
// The menu's side of the two modals

// Whether either modal that can own the windowed player is open, or the Clips editor.
// While it is, the page under it is neither hovered nor clicked (`menu_draw` blocks the
// kit) and its update swallowed the frame's keys.
clip_modal_active :: proc() -> bool {
	return news_popup_is_open() || clips_overlay_is_open() || clips_editor_is_open()
}

// Swallows this frame's input for a modal over the menu: the kit's gathered keys and
// clicks are cleared before the page is drawn (a text field under it loses the keyboard
// too, and a drag ends).
clip_modal_consume :: proc(menu: ^Menu) {
	k := &menu.kit
	k.gathered = {}
	k.mouse_down = false
	ui.edit_stop(k)
	k.edit.dirty = nil
	k.edit.entered = nil
}

// A modal's button, drawn only: its click is taken in the update pass from the same
// layout, so the button the player sees and the one clicked are the same rectangle.
clip_modal_draw_button :: proc(k: ^ui.Kit, rect: rl.Rectangle, caption: string, primary: bool) {
	if rect.width <= 0 || rect.height <= 0 do return
	hot := k.ui != nil && ui.inside(k.ui.mouse, rect.x, rect.y, rect.width, rect.height)
	ui.button_ground(k, rect.x, rect.y, rect.width, rect.height, primary, false, hot)
	tw := ui.width_of(k.ui, ui.BUTTON, caption)
	ui.text_mid(k, ui.BUTTON, caption, rect.x + (rect.width - tw) / 2, rect.y + rect.height / 2, ui.TEXT)
}

// A note centred in `rect` (a loading line, an error), wrapped inside it when it is too
// wide for one line.
clip_note_center :: proc(k: ^ui.Kit, rect: rl.Rectangle, text: string, style: ui.Style, color: rl.Color) {
	if text == "" || k.ui == nil do return
	width := max(rect.width - 48, 80)
	tw := ui.width_of(k.ui, style, text)
	if tw <= width && !strings.contains_rune(text, '\n') {
		ui.text_mid(k, style, text, rect.x + (rect.width - tw) / 2, rect.y + rect.height / 2, color)
		return
	}
	h := site_text_height(k, style, text, width)
	site_draw_text(k, style, text, rect.x + (rect.width - width) / 2, rect.y + (rect.height - h) / 2, width, color)
}

// "m:ss" for a playback position or length, in the temp allocator.
clip_clock_text :: proc(seconds: f32) -> string {
	s := int(seconds)
	if s < 0 do s = 0
	return fmt.tprintf("%d:%02d", s / 60, s % 60)
}

// The menu's one Player, updated once per menu frame (never in the in-game settings
// menu, which has no popup or overlay).
clip_playback_update :: proc(menu: ^Menu) {
	if menu.in_game {
		if clip_player.open do clip_player_close()
		return
	}
	clip_player_update()
}

// The Player and the finished jobs let go with the menu; jobs still downloading are
// left to finish caching into demos/ (the next menu reaps them when they are done).
clip_playback_destroy :: proc(menu: ^Menu) {
	_ = menu
	clip_player_close()
	clip_media_end_frame()
}

// The windowed video drawn over its modal's placeholder, in window pixels. Called at the
// end of menu_draw, after the UI pass and before the render batch is flushed with the
// pointer on top, so the player's raylib draws join the menu's batch under the default
// alpha blend.
clip_modal_draw_video :: proc(menu: ^Menu, u: ^ui.Ui) {
	if !clip_player.open do return
	rect: rl.Rectangle
	ok: bool
	switch clip_player.owner {
	case .Popup:
		rect, ok = news_popup_video_rect_now(&menu.kit)
	case .Overlay:
		rect, ok = clips_overlay_video_rect_now(&menu.kit)
	case .Editor:
		rect, ok = clips_editor_video_rect_now(&menu.kit)
	case .None:
		return
	}
	if !ok do return
	pixels := ui.pixels(u, rect)
	pixels.x += u.origin.x
	pixels.y += u.origin.y
	clip_player_draw(pixels)
}
