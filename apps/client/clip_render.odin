package main

// Rendering a local clip's video on demand, from the Clips page: replay its demo offscreen,
// capture the frames into an MJPEG AVI, re-simulate the game's own sounds into a WAV, and
// encode both with the voice track into an MP4. Nothing is captured while a match is
// played: F5 saves only the demo and voice, and this runs when the player asks for the
// video (RENDER VIDEO), opens the editor on a clip without one, or uploads a clip whose
// video is missing or stale.
//
// The menu stays the screen and stays alive under the render. A demo render starts its own
// online.Line and match.Match (match_play_demo), drives the demo in fixed frame steps and
// draws it through the game's window; the audio device is muted and the game's sounds are
// mixed by the same clip_audio timeline the old live capture used. An AVI that already
// exists only needs the MP4 pass (after the editor cut it, for an older clip, or to retry
// a failed encode). Every stage is stepped by the main loop so the loading screen and
// window title show progress and Escape cancels.
//
// The AVI is written beside the demo, its game WAV only for the video window (the voice
// WAV already covers the whole clip segment), then an MP4 is encoded from those files.
// The MP4 is written to a .tmp first and renamed only when whole, so a cancel or a failure
// never leaves a broken .mp4 that looks finished.

import "core:fmt"
import "core:log"
import "core:os"
import "core:strconv"
import "core:strings"

import rl "vendor:raylib"

import sim "../../core/game"
import "../../core/utils"
import "clipvideo"
import "demo"
import "match"
import "menu"
import "online"
import "sound"

Clip_Render_Stage :: enum {
	Idle,
	Seeking,
	Capturing,
	Finishing,
	Encoding,
}

Clip_Render :: struct {
	active:      bool,
	stage:       Clip_Render_Stage,
	name:        string, // owned: the clip's stem in demos/
	then:        menu.Clip_Render_Then,
	preset:      match.Clip_Video_Preset,
	// a demo render's own line and match
	match:       ^match.Match,
	line:        online.Line,
	line_up:     bool,
	match_up:    bool,
	muted:       bool,
	old_volume:  f32,
	// the video window being rendered: the last start_tick..start_tick+target_ticks
	start_tick:  u32,
	target_ticks: u32,
	step:        int,
	frames_total: int,
	frames_done: int,
	jpeg_w:      int,
	jpeg_h:      int,
	frames:      [dynamic][]u8, // JPEG frames captured, owned
	capture_pending: bool,
	// the MP4 pass, from the AVI (and WAVs) just written or already there
	mp4:         clipvideo.Mp4_Encode,
	mp4_tmp:     string, // owned: the .mp4.tmp being encoded
	error:       utils.Short_String(240),
}

// The seconds of video a clip asks to be rendered, from its .clip hint written by
// clip_save; without one (an older clip, or one saved with the hint gone) the whole demo
// up to the 30-second window.
clip_render_seconds :: proc(name: string, demo_ticks: u32) -> i32 {
	if data, err := os.read_entire_file(demo.clip_meta_path(name), context.temp_allocator); err == nil && len(data) > 0 {
		seconds, ok := strconv.parse_int(strings.trim_space(string(data)))
		if ok && seconds > 0 do return i32(clamp(seconds, 1, match.CLIP_VIDEO_MAX_SECONDS))
	}
	seconds := i32(demo_ticks / sim.TICK_RATE)
	if seconds < 1 do seconds = 1
	return clamp(seconds, 1, match.CLIP_VIDEO_MAX_SECONDS)
}

@(private = "file")
clip_render_set_title :: proc(text: string) {
	rl.SetWindowTitle(strings.clone_to_cstring(text, context.temp_allocator))
}

@(private = "file")
clip_render_set_error :: proc(r: ^Clip_Render, text: string) {
	utils.short_string_set(&r.error, text)
}

@(private = "file")
clip_render_set_c_error :: proc(r: ^Clip_Render) {
	msg := strings.trim_space(utils.short_string_text(&r.mp4.error))
	if msg == "" do msg = "the clip video couldn't be encoded"
	utils.short_string_set(&r.error, msg)
}

// The screen the render shows while it is not drawing the game (seeking, writing the AVI,
// encoding the MP4), and the share of its progress bar.
clip_render_progress :: proc(r: ^Clip_Render) -> (text: string, share: f32) {
	switch r.stage {
	case .Seeking:
		target := f32(r.start_tick)
		at := f32(match.demo_at(r.match))
		if target > 0 do share = clamp(at / target, 0, 1)
		text = "Preparing the clip's demo..."
	case .Capturing:
		text = fmt.tprintf("Rendering clip video: %d / %d", r.frames_done, r.frames_total)
		if r.frames_total > 0 do share = f32(r.frames_done) / f32(r.frames_total)
	case .Finishing:
		text = "Writing the clip video..."
	case .Encoding:
		text = fmt.tprintf("Encoding clip video: %d / %d", r.frames_done, r.frames_total)
		if r.frames_total > 0 do share = f32(r.frames_done) / f32(r.frames_total)
	case .Idle:
	}
	return
}

@(private = "file")
clip_render_drop_frames :: proc(r: ^Clip_Render) {
	for f in r.frames do delete(f)
	delete(r.frames)
	r.frames = nil
}

// The render's demo, line, sound and MP4 state let go; the name and error stay for the
// finish handler. Safe on a render that is only partly begun or already finished.
clip_render_cleanup :: proc(client: ^Client) {
	r := &client.clip_render
	if r.match_up {
		if r.match != nil {
			r.match.render = false
			match.match_end(r.match)
			free(r.match)
			r.match = nil
		}
		r.match_up = false
	}
	if r.line_up {
		online.line_shutdown(&r.line)
		r.line_up = false
	}
	if r.muted {
		rl.SetMasterVolume(r.old_volume)
		sound.sound_silence(&client.sound)
		r.muted = false
	}
	clipvideo.mp4_encode_destroy(&r.mp4)
	clip_render_drop_frames(r)
	if r.mp4_tmp != "" {
		_ = os.remove(r.mp4_tmp)
		delete(r.mp4_tmp)
		r.mp4_tmp = ""
	}
	if r.name != "" {
		delete(r.name)
		r.name = ""
	}
}

// After the render is over (success, failure or cancel): let go of everything and tell
// the Clips page, which refreshes its list and carries out the requested follow-up.
@(private = "file")
clip_render_done :: proc(client: ^Client, ok, cancelled: bool) {
	r := &client.clip_render
	name := strings.clone(r.name, context.temp_allocator)
	then := r.then
	msg := strings.clone(utils.short_string_text(&r.error), context.temp_allocator)
	clip_render_cleanup(client)
	r.active = false
	r.stage = .Idle
	rl.SetWindowTitle("Soldat Reloaded")
	cursor_follow(client.screen)
	if m, is_menu := client.screen.(^menu.Menu); is_menu {
		menu.clips_render_finished(m, name, then, ok, msg, cancelled)
	}
}

@(private = "file")
clip_render_fail :: proc(client: ^Client, why: string) {
	log.warnf("clip render: %s", why)
	clip_render_set_error(&client.clip_render, why)
	clip_render_done(client, false, false)
}

@(private = "file")
clip_render_cancel :: proc(client: ^Client) {
	clip_render_done(client, false, true)
}

// Start the render of clip `name` for the Clips page: from its demo when it has no AVI or
// when `force` recaptures an unedited clip, else the MP4 pass over the AVI and WAVs.
// `then` is carried out by the menu when it succeeds. False (with
// menu.clips_render_finished already told) when it couldn't start.
clip_render_start :: proc(client: ^Client, name: string, then: menu.Clip_Render_Then, force := false) -> bool {
	r := &client.clip_render
	if r.active {
		log.warn("clip render: one is already running")
		return false
	}
	clip_render_cleanup(client) // anything left from an earlier failure
	r^ = {}
	r.name = strings.clone(name)
	r.then = then
	r.preset = match.clip_render_preset(client.config.demos.clip_video_quality)
	r.step = int(r.preset.step)
	r.frames = make([dynamic][]u8)
	r.active = true
	rl.HideCursor()

	avi_path := demo.avi_path(r.name)
	if force && !utils.file_exists(demo.edit_path(r.name)) {
		// RE-RENDER on an unedited clip: drop the old capture and replay the demo under
		// the current preset and size cap. An edited clip keeps its cut AVI.
		_ = os.remove(avi_path)
		_ = os.remove(demo.mp4_path(r.name))
		_ = os.remove(demo.game_audio_path(r.name))
	}
	if utils.file_exists(avi_path) {
		// The video exists: only the web MP4 has to be made from it.
		r.mp4_tmp = strings.concatenate({demo.mp4_path(r.name), ".tmp"})
		if !clipvideo.mp4_encode_begin(&r.mp4, r.mp4_tmp, avi_path, demo.wav_path(r.name), demo.game_audio_path(r.name), r.preset.video_kbps) {
			clip_render_set_c_error(r)
			clip_render_done(client, false, false)
			return false
		}
		r.stage = .Encoding
		r.frames_total = r.mp4.frame_count
		r.frames_done = 0
		return true
	}

	// No AVI: replay the demo and capture it. Anything stale beside the demo would be
	// mistaken for this render's, so it goes first.
	_ = os.remove(demo.mp4_path(r.name))
	_ = os.remove(demo.game_audio_path(r.name))
	if !online.line_init(&r.line) {
		clip_render_fail(client, "the demo's line couldn't be opened")
		return false
	}
	r.line_up = true
	m := new(match.Match)
	if error, ok := match.match_play_demo(m, &r.line, r.name, client.config, client.mod, &client.sound); !ok {
		free(m)
		clip_render_fail(client, error)
		return false
	}
	r.match = m
	r.match_up = true
	m.render = true
	header_ticks := m.playback.player.header.ticks
	if header_ticks == 0 {
		clip_render_fail(client, "the demo has no ticks to render")
		return false
	}
	seconds := clip_render_seconds(r.name, header_ticks)
	step := u32(r.step)
	if step == 0 {
		clip_render_fail(client, "the clip video preset has no frame rate")
		return false
	}
	target := u32(seconds) * sim.TICK_RATE
	if target > header_ticks do target = header_ticks
	target = (target / step) * step
	frames := int(target / step)
	if frames <= 0 {
		clip_render_fail(client, "the demo is too short for a video frame")
		return false
	}
	r.target_ticks = target
	r.frames_total = frames
	r.frames_done = 0
	r.start_tick = header_ticks - target

	r.old_volume = rl.GetMasterVolume()
	rl.SetMasterVolume(0)
	r.muted = true

	if r.start_tick > 0 {
		m.playback.seek_to = r.start_tick
		m.playback.seeking = true
		r.stage = .Seeking
		clip_render_set_title(fmt.tprintf("Rendering clip: preparing %s...", r.name))
		return true
	}
	// From the demo's first tick: start capturing now.
	sound.sound_silence(&client.sound)
	sound.clip_audio_begin(&client.sound, m.clips.ticks)
	r.start_tick = m.clips.ticks
	r.stage = .Capturing
	clip_render_set_title(fmt.tprintf("Rendering clip: 1 / %d", r.frames_total))
	return true
}

// The seek finished: start the game-audio timeline and let the capture frames come.
@(private = "file")
clip_render_begin_capture :: proc(client: ^Client) {
	r := &client.clip_render
	sound.sound_silence(&client.sound)
	sound.clip_audio_begin(&client.sound, r.match.clips.ticks)
	r.start_tick = r.match.clips.ticks
	r.frames_done = 0
	r.capture_pending = false
	r.stage = .Capturing
	clip_render_set_title(fmt.tprintf("Rendering clip: 1 / %d", r.frames_total))
}

// The captured frames, the game WAV and the AVI are written, then the MP4 pass begins.
@(private = "file")
clip_render_finish_capture :: proc(client: ^Client) {
	r := &client.clip_render
	if len(r.frames) == 0 || r.jpeg_w <= 0 || r.jpeg_h <= 0 {
		clip_render_fail(client, "no video frames were captured")
		return
	}
	// Keep the AVI under its size cap, dropping the oldest frames (and their audio) if a
	// long, busy clip would pass it.
	drop := 0
	for len(r.frames) - drop > 1 && match.clip_avi_size(r.frames[drop:]) > match.CLIP_VIDEO_MAX_BYTES do drop += 1
	if match.clip_avi_size(r.frames[drop:]) > match.CLIP_VIDEO_MAX_BYTES {
		clip_render_fail(client, fmt.tprintf("the clip's video is too large to write (over %d MiB); render a lower video quality or a shorter clip", match.CLIP_VIDEO_MAX_BYTES >> 20))
		return
	}
	kept := len(r.frames) - drop
	avi := clipvideo.avi_encode(r.frames[drop:], r.jpeg_w, r.jpeg_h, r.preset.fps, context.allocator)
	if len(avi) == 0 {
		clip_render_fail(client, "the clip's video couldn't be written")
		return
	}
	wrote := utils.write_file(demo.avi_path(r.name), avi)
	delete(avi)
	if !wrote {
		clip_render_fail(client, "the clip's video file couldn't be written")
		return
	}
	// The game's sounds for the video window (the voice WAV already covers the whole
	// segment and is tail-aligned when the video is muxed).
	game_ok := false
	if r.match != nil && r.match.sounds != nil {
		start := r.start_tick + u32(drop) * u32(r.step)
		game_ok = sound.clip_audio_save(r.match.sounds, demo.game_audio_path(r.name), start, u32(kept) * u32(r.step))
	}
	if !game_ok do _ = os.remove(demo.game_audio_path(r.name))

	// The demo's match is no longer needed once its audio has been saved.
	clip_render_drop_frames(r)
	if r.match_up {
		if r.match != nil {
			r.match.render = false
			match.match_end(r.match)
			free(r.match)
			r.match = nil
		}
		r.match_up = false
	}
	if r.line_up {
		online.line_shutdown(&r.line)
		r.line_up = false
	}
	if r.muted {
		rl.SetMasterVolume(r.old_volume)
		sound.sound_silence(&client.sound)
		r.muted = false
	}

	r.mp4_tmp = strings.concatenate({demo.mp4_path(r.name), ".tmp"})
	if !clipvideo.mp4_encode_begin(&r.mp4, r.mp4_tmp, demo.avi_path(r.name), demo.wav_path(r.name), demo.game_audio_path(r.name), r.preset.video_kbps) {
		clip_render_set_c_error(r)
		clip_render_done(client, false, false)
		return
	}
	r.stage = .Encoding
	r.frames_total = r.mp4.frame_count
	r.frames_done = 0
	clip_render_set_title(fmt.tprintf("Encoding clip: 0 / %d", r.frames_total))
}

// One step of the render, called by main's update while it is active. Escape cancels.
clip_render_update :: proc(client: ^Client, dt: f32) {
	r := &client.clip_render
	if !r.active do return
	if rl.IsKeyPressed(.ESCAPE) {
		clip_render_cancel(client)
		return
	}
	switch r.stage {
	case .Seeking:
		req := match.match_update(r.match, client.config, &client.sound, 0, 0, dt, true)
		if _, leave := req.(match.Leave); leave {
			clip_render_fail(client, "the demo ended before it could be rendered")
			return
		}
		if !r.match.playback.seeking {
			clip_render_begin_capture(client)
		}
	case .Capturing:
		if r.capture_pending do return // the frame is drawn, its readback follows
		if r.frames_done >= r.frames_total {
			r.stage = .Finishing
			clip_render_set_title(fmt.tprintf("Writing %s...", r.name))
			return
		}
		req := match.match_update(r.match, client.config, &client.sound, r.step, 0, dt, true)
		if _, leave := req.(match.Leave); leave {
			clip_render_fail(client, "the demo ended before the clip was finished")
			return
		}
		r.capture_pending = true
		clip_render_set_title(fmt.tprintf("Rendering clip: %d / %d", r.frames_done + 1, r.frames_total))
	case .Finishing:
		clip_render_finish_capture(client)
	case .Encoding:
		switch clipvideo.mp4_encode_step(&r.mp4) {
		case .Encoding:
			r.frames_done = r.mp4.frame
			clip_render_set_title(fmt.tprintf("Encoding clip: %d / %d", r.frames_done, r.frames_total))
		case .Done:
			r.frames_done = r.mp4.frame
			if info, stat_err := os.stat(r.mp4_tmp, context.temp_allocator); stat_err != nil {
				clip_render_fail(client, "the encoded MP4 couldn't be read back")
				return
			} else if info.size > i64(menu.CLIPS_MP4_MAX_BYTES) {
				clip_render_fail(client, fmt.tprintf("the encoded MP4 is %d KiB, over the website's %d KiB limit; render a lower video quality or a shorter clip", info.size / 1024, menu.CLIPS_MP4_MAX_BYTES / 1024))
				return
			}
			final := demo.mp4_path(r.name)
			_ = os.remove(final) // another version, from before or an earlier render
			if err := os.rename(r.mp4_tmp, final); err != nil {
				clip_render_fail(client, "the encoded MP4 couldn't be put in place")
				return
			}
			delete(r.mp4_tmp)
			r.mp4_tmp = ""
			clip_render_done(client, true, false)
		case .Failed:
			clip_render_set_c_error(r)
			clip_render_done(client, false, false)
		case .Idle:
			clip_render_fail(client, "the MP4 encoder stopped unexpectedly")
		}
	case .Idle:
	}
}

// Draws the render: the game frame while capturing (the captured frame must not have a
// progress overlay on it), and the loading screen with progress in every other stage.
clip_render_draw :: proc(client: ^Client) {
	r := &client.clip_render
	if !r.active do return
	if r.stage == .Capturing && r.match != nil {
		match.match_draw(r.match, &client.ui, client.config)
		return
	}
	text, share := clip_render_progress(r)
	menu.loading_draw(&client.ui, text, share)
}

// After EndDrawing: grab the frame just drawn during the capture stage, resized to the
// preset's width and JPEG encoded. The readback is the window's pixels, as the old live
// capture did; here it is synchronous, because the demo is not played in real time.
clip_render_after_draw :: proc(client: ^Client) {
	r := &client.clip_render
	if !r.active || r.stage != .Capturing || !r.capture_pending || r.match == nil do return
	r.capture_pending = false
	img := rl.LoadImageFromScreen()
	if img.data == nil || img.width <= 0 || img.height <= 0 {
		if img.data != nil do rl.UnloadImage(img)
		clip_render_fail(client, "the window's pixels couldn't be read for the clip")
		return
	}
	defer rl.UnloadImage(img)
	if img.format != .UNCOMPRESSED_R8G8B8A8 do rl.ImageFormat(&img, .UNCOMPRESSED_R8G8B8A8)
	if img.data == nil || img.format != .UNCOMPRESSED_R8G8B8A8 {
		clip_render_fail(client, "the captured frame couldn't be converted to RGBA")
		return
	}
	sw, sh := int(img.width), int(img.height)
	if r.jpeg_w == 0 {
		r.jpeg_w, r.jpeg_h = match.clip_video_dims(sw, sh, r.preset.max_width)
		if r.jpeg_w <= 0 || r.jpeg_h <= 0 {
			clip_render_fail(client, "the window has no usable size for the clip video")
			return
		}
	}
	src := ([^]u8)(img.data)[:sw * sh * 4]
	jpeg: []u8
	if sw == r.jpeg_w && sh == r.jpeg_h {
		jpeg = match.clip_jpeg_encode_rgba(raw_data(src), r.jpeg_w, r.jpeg_h, r.preset.quality, context.allocator)
	} else {
		resized := match.clip_resize_rgba(src, sw, sh, r.jpeg_w, r.jpeg_h, context.temp_allocator)
		if resized != nil {
			jpeg = match.clip_jpeg_encode_rgba(raw_data(resized), r.jpeg_w, r.jpeg_h, r.preset.quality, context.allocator)
		}
	}
	if len(jpeg) == 0 {
		clip_render_fail(client, "a clip video frame couldn't be JPEG encoded")
		return
	}
	append(&r.frames, jpeg)
	r.frames_done += 1
	if r.frames_done >= r.frames_total {
		r.stage = .Finishing
		clip_render_set_title(fmt.tprintf("Writing %s...", r.name))
	}
}

// A render still running when the client closes: let go without telling the menu.
clip_render_abort :: proc(client: ^Client) {
	r := &client.clip_render
	if !r.active do return
	clip_render_cleanup(client)
	r.active = false
	r.stage = .Idle
	rl.SetWindowTitle("Soldat Reloaded")
}
