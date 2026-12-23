package match

import "base:runtime"
import cc "core:c"
import "core:log"
import "core:os"
import "core:path/filepath"
import "core:sync"
import "core:thread"

import rl "vendor:raylib"
import stbi "vendor:stb/image"

import sim "../../../core/game"
import res "../../../core/resources"
import "../../../core/utils"
import "../online"

// Clip video: the last seconds of what was on screen, as an MJPEG AVI beside the clip's
// demo and voice, for the website to transcode to MP4.
//
// While online in a round with clips enabled, and while the Demos page's Clip video
// choice is not Off, the rendered window is read back after EndDrawing, resized to at
// most the preset's width (the window's aspect, even sides), JPEG encoded at its quality,
// and kept in a rolling timeline at its frame rate: a frame every TICK_RATE / fps ticks,
// labelled with the clips.ticks tick it shows. The presets are demos.clip_video_quality's
// (clip_video_preset): Low 480 wide at 15 fps and JPEG 80, Medium 720 at 20 and 82, High
// 960 at 30 and 85, Very high 1280 at 30 and 82, Ultra 1920 (1080p) at 30 and 80; Off
// captures nothing, so clips keep only the demo and voice. Only min(clips.clip_seconds,
// 30) seconds are kept, and at most ~64 MiB of frames; older frames are let go as the
// round goes on. The round's end (clips_drop), a resize of the window and a changed
// preset start the video over; a capture failure turns video off for the match (with one
// warning) and clips are still saved and uploaded without it.
//
// The screen readback is on the game thread; resizing the frame (clip_resize_rgba) and
// JPEG encoding run on a worker thread, at most one frame in flight. A slow encode skips
// a frame slot (the AVI then repeats the frame before) instead of holding up play.
//
// At clip_save the selected demo segment is covered from its last min(segment, 30 s):
// frames are sampled on the clip's grid (its preset's step), slots whose frame was
// skipped (settings or Escape open, SSM overlay, a minimized window) repeat the frame
// before them, and the AVI is written beside the demo as <stem>.avi. Both the video and
// the audio start at the same tick: video_start_ms, which the upload sends, is the
// video's first tick less the segment's begin, and the platform trims the WAV by it
// before muxing.
//
// The AVI is a plain RIFF/AVI: LIST hdrl (avih, LIST strl with a MJPG vids strh and a
// BITMAPINFOHEADER strf) and LIST movi of `00dc` chunks holding the JPEG frames, no
// index. Its frame count and frame rate are all the upload needs to recover
// video_start_ms from the demo's length.

CLIP_VIDEO_MAX_SECONDS :: 30
CLIP_VIDEO_MAX_BYTES :: 64 << 20 // decoded AVI the platform takes
CLIP_REQUEST_MAX_BYTES :: 128 << 20 // the platform's whole upload request cap
CLIP_VIDEO_BUFFER_MAX_BYTES :: 64 << 20 // rolling frames kept in memory at most

// The High preset's values, and the JPEG encoder's default quality.
CLIP_VIDEO_FPS :: 30
CLIP_VIDEO_WIDTH_MAX :: 960
CLIP_VIDEO_QUALITY :: 85
CLIP_VIDEO_STEP :: sim.TICK_RATE / CLIP_VIDEO_FPS // 2 ticks a frame

// What a clip video preset captures: its widest frames, the frames a second kept, the
// JPEG quality and the ticks between two frames. Off keeps nothing.
Clip_Video_Preset :: struct {
	enabled:   bool,
	max_width: int,
	fps:       int,
	quality:   int,
	step:      u32,
}

// demos.clip_video_quality's presets: Low 480 wide at 15 fps and JPEG 80; Medium 720 at
// 20 and 82; High 960 at 30 and 85; Very high 1280 at 30 and 82; Ultra 1920 at 30 and
// 80; Off disabled. Each fps divides TICK_RATE 60: Very high, High and Ultra every 2
// ticks, Medium 3, Low 4.
@(rodata)
CLIP_VIDEO_PRESETS := [res.Clip_Video_Quality]Clip_Video_Preset {
	.Off       = {enabled = false},
	.Low       = {enabled = true, max_width = 480, fps = 15, quality = 80, step = sim.TICK_RATE / 15},
	.Medium    = {enabled = true, max_width = 720, fps = 20, quality = 82, step = sim.TICK_RATE / 20},
	.High      = {enabled = true, max_width = CLIP_VIDEO_WIDTH_MAX, fps = CLIP_VIDEO_FPS, quality = CLIP_VIDEO_QUALITY, step = CLIP_VIDEO_STEP},
	.Very_High = {enabled = true, max_width = 1280, fps = 30, quality = 82, step = sim.TICK_RATE / 30},
	.Ultra     = {enabled = true, max_width = 1920, fps = 30, quality = 80, step = sim.TICK_RATE / 30},
}

// The preset of a demos.clip_video_quality choice; High for a value that isn't one.
clip_video_preset :: proc(quality: res.Clip_Video_Quality) -> Clip_Video_Preset {
	if int(quality) < 0 || int(quality) >= len(CLIP_VIDEO_PRESETS) do return CLIP_VIDEO_PRESETS[.High]
	return CLIP_VIDEO_PRESETS[quality]
}

Clip_Video_Frame :: struct {
	tick: u32, // Clips.ticks when it was captured: the demo tick it shows
	data: []u8, // JPEG bytes, owned
}

// A captured full-resolution screen image on its way to a frame: resizing it to the
// clip's size (with the fast RGBA resampler) and JPEG encoding it happen on a worker
// thread, so the game's frame is not held up by the encoder and the full-resolution
// image is not followed by CPU work on the main thread.
Clip_Video_Encode :: struct {
	img:       rl.Image, // the screen image, owned by the worker once started
	tick:      u32,
	out_w:     int,
	out_h:     int,
	quality:   int,
	jpeg:      []u8, // the encoded frame, owned; the main thread takes it
	ok:        bool,
	done:      bool, // atomic
	thread:    ^thread.Thread,
}

Clip_Video :: struct {
	frames:     [dynamic]Clip_Video_Frame,
	bytes:      int, // sum of the frames' JPEG sizes
	width:      int, // the size the frames are captured at; 0 before the first frame
	height:     int,
	next_tick:  u32, // Clips.ticks at which the next frame is due
	armed:      bool, // next_tick is set
	failed:     bool, // capture failed: video stays off for the match
	max_width:  int, // the preset's: at most this wide; 0 when Off or not yet set
	fps:        int, // the preset's frames a second; 0 when Off or not yet set
	quality:    int, // the preset's JPEG quality
	step:       u32, // the preset's ticks a frame
	encode:     Clip_Video_Encode, // the frame being encoded, if one is
}

// The size a captured window is resized to: at most `max_width` wide (the clip's preset),
// the window's aspect kept, both sides even and at least 2. None for a width that isn't one.
clip_video_dims :: proc(src_w, src_h, max_width: int) -> (w, h: int) {
	if src_w <= 0 || src_h <= 0 || max_width <= 0 do return 0, 0
	w = min(src_w, max_width)
	w -= w % 2
	if w < 2 do w = 2
	h = (src_h * w + src_w / 2) / src_w // rounded to the nearest pixel
	h -= h % 2
	if h < 2 do h = 2
	return w, h
}

// The seconds of video kept: min(clip_seconds, 30), in ticks.
clip_video_window_ticks :: proc(match: ^Match) -> u32 {
	seconds := clip_seconds(match)
	if seconds <= 0 do return 0
	if seconds > CLIP_VIDEO_MAX_SECONDS do seconds = CLIP_VIDEO_MAX_SECONDS
	return u32(seconds) * sim.TICK_RATE
}

@(private = "file")
clip_video_clear_frames :: proc(v: ^Clip_Video) {
	for f in v.frames do delete(f.data)
	clear(&v.frames)
	v.bytes = 0
}

// The worker's image is freed and its thread joined: on a change of preset, a failure, a
// round end or the match's end. A finished frame not yet taken is let go of too.
@(private = "file")
clip_video_stop_worker :: proc(v: ^Clip_Video) {
	job := &v.encode
	if job.thread != nil {
		thread.join(job.thread)
		thread.destroy(job.thread)
		job.thread = nil
	}
	if job.jpeg != nil {
		delete(job.jpeg)
		job.jpeg = nil
	}
	if job.img.data != nil {
		rl.UnloadImage(job.img)
		job.img = {}
	}
	job.ok = false
	job.done = false
}

// The preset's values on the clip: the choice capture starts from, and any change of it
// while online. True when the choice differs from the one the clip had; the rolling
// video then starts over (Off lets every frame go) and the clip's fields take the new
// preset's. `enabled` is whether the new choice captures at all.
clip_video_configure :: proc(v: ^Clip_Video, quality: res.Clip_Video_Quality) -> (changed, enabled: bool) {
	p := clip_video_preset(quality)
	enabled = p.enabled
	changed = v.max_width != p.max_width || v.fps != p.fps || v.quality != p.quality || v.step != p.step
	if !changed do return
	clip_video_stop_worker(v)
	clip_video_clear_frames(v)
	if !p.enabled { // Off keeps no rolling video at all: the frames' array is let go too
		delete(v.frames)
		v.frames = nil
	}
	v.armed = false
	v.next_tick = 0
	v.max_width, v.fps, v.quality, v.step = p.max_width, p.fps, p.quality, p.step
	return
}

// Whether the config's clip video choice is any preset but Off: with it Off, clips keep
// the demo and voice alone, with no screen capture and no game audio for a web video.
clip_video_quality_on :: proc(match: ^Match) -> bool {
	if match.config == nil do return false
	return clip_video_preset(match.config.demos.clip_video_quality).enabled
}

// Whether video is being captured: online on a live line, in a round with clips on, and
// the clip video choice not Off.
clip_video_on :: proc(match: ^Match) -> bool {
	c := &match.clips
	if match.mode != .Online || match.line == nil do return false
	if !online.line_live(match.line) do return false
	if !clip_video_quality_on(match) do return false
	if clip_seconds(match) == 0 || c.round == 0 || c.round != match.line.round do return false
	return true
}

// The frames let go of: the round over, the line lost, the match ended. A capture
// failure stays remembered (and logged once) for the match; the size the window was
// captured at is kept for the same size next round.
clip_video_drop :: proc(v: ^Clip_Video) {
	clip_video_stop_worker(v)
	clip_video_clear_frames(v)
	delete(v.frames)
	v.frames = nil
	v.armed = false
	v.next_tick = 0
}

// Let go of the frames before `cutoff_tick`, and of the oldest beyond the memory cap.
clip_video_trim :: proc(c: ^Clips, cutoff_tick: u32) {
	v := &c.video
	n := len(v.frames)
	drop := 0
	for drop < n {
		f := &v.frames[drop]
		if f.tick >= cutoff_tick && v.bytes <= CLIP_VIDEO_BUFFER_MAX_BYTES do break
		v.bytes -= len(f.data)
		delete(f.data)
		drop += 1
	}
	if drop == 0 do return
	if drop < n {
		copy(v.frames[:n - drop], v.frames[drop:])
	}
	resize(&v.frames, n - drop)
}

// The worker: make the full-resolution screen image RGBA, resize it to the frame's size
// with the fast resampler and JPEG encode it. raylib's image format, our resampler and
// stb are CPU-only, so this can run away from the game's thread; the image is unloaded
// here, the JPEG goes back to the main thread. Only the one job at a time is started by
// clip_video_capture.
@(private = "file")
clip_video_encode_worker :: proc(data: rawptr) {
	job := (^Clip_Video_Encode)(data)
	img := job.img
	ok := false
	if img.data != nil && img.width > 0 && img.height > 0 {
		if img.format != .UNCOMPRESSED_R8G8B8A8 {
			rl.ImageFormat(&img, .UNCOMPRESSED_R8G8B8A8)
		}
		if img.data != nil && img.format == .UNCOMPRESSED_R8G8B8A8 {
			sw, sh := int(img.width), int(img.height)
			if sw == job.out_w && sh == job.out_h {
				job.jpeg = clip_jpeg_encode_rgba(img.data, job.out_w, job.out_h, job.quality, context.allocator)
			} else {
				src := ([^]u8)(img.data)[:sw * sh * 4]
				resized := clip_resize_rgba(src, sw, sh, job.out_w, job.out_h, context.allocator)
				if resized != nil {
					job.jpeg = clip_jpeg_encode_rgba(raw_data(resized), job.out_w, job.out_h, job.quality, context.allocator)
					delete(resized)
				}
			}
			ok = len(job.jpeg) > 0
		}
	}
	if img.data != nil do rl.UnloadImage(img)
	job.img = {}
	job.ok = ok
	sync.atomic_store(&job.done, true)
}

// Takes a finished encode, if there is one: joins its thread, appends the frame (or
// records the capture failure). Called at the start of every capture pass, so a frame
// whose encode finished while the window was paused is still taken.
@(private = "file")
clip_video_take_encoded :: proc(match: ^Match, v: ^Clip_Video) {
	job := &v.encode
	if job.thread == nil || !sync.atomic_load(&job.done) do return
	c := &match.clips
	thread.join(job.thread)
	thread.destroy(job.thread)
	job.thread = nil
	ok := job.ok
	if !ok {
		clip_video_fail(v, "the frame couldn't be resized or JPEG encoded")
		return
	}
	if v.width != 0 && (v.width != job.out_w || v.height != job.out_h) do clip_video_clear_frames(v)
	v.width, v.height = job.out_w, job.out_h
	append(&v.frames, Clip_Video_Frame{tick = job.tick, data = job.jpeg})
	v.bytes += len(job.jpeg)
	job.jpeg = nil
	job.ok = false
	job.done = false
	window := clip_video_window_ticks(match)
	if window > 0 {
		cutoff := u32(0) if c.ticks <= window else c.ticks - window
		clip_video_trim(c, cutoff)
	}
}

@(private = "file")
clip_video_fail :: proc(v: ^Clip_Video, why: string) {
	if v.failed do return
	v.failed = true
	clip_video_stop_worker(v)
	clip_video_clear_frames(v)
	log.warnf("clip video capture is off for this match: %s", why)
}

// After EndDrawing, each frame: when online in a round with clips on, and not held up by
// the settings, the Escape menu, the SSM overlay or a minimized window, a frame is taken
// every step ticks of the clip's preset. The screen readback itself must be on the game's
// thread; resizing and JPEG encoding run on a worker thread, and at most one encode is in
// flight, so a slow encoder skips a slot (the AVI then repeats the frame before) instead
// of holding up the game. The config's choice is read each frame, so a change while
// online starts the video over, and Off stops capturing and lets the frames go.
clip_video_capture :: proc(match: ^Match) {
	c := &match.clips
	v := &c.video
	if v.encode.thread != nil && sync.atomic_load(&v.encode.done) do clip_video_take_encoded(match, v)
	if v.failed || match.config == nil do return
	clip_video_configure(v, match.config.demos.clip_video_quality)
	if !clip_video_on(match) do return
	if match.in_settings || match.settings do return
	if .Escape in match.hud.menus.open do return
	if ssm_overlay_active(match) do return
	if rl.IsWindowMinimized() do return
	if rl.GetRenderWidth() <= 0 || rl.GetRenderHeight() <= 0 do return
	if !v.armed {
		v.armed = true
		v.next_tick = c.ticks
	}
	if c.ticks < v.next_tick do return
	if v.encode.thread != nil do return // the last frame is still being encoded: skip this slot

	img := rl.LoadImageFromScreen()
	if img.data == nil || img.width <= 0 || img.height <= 0 {
		if img.data != nil do rl.UnloadImage(img)
		clip_video_fail(v, "the window's pixels couldn't be read")
		return
	}
	width, height := clip_video_dims(int(img.width), int(img.height), v.max_width)
	if width <= 0 || height <= 0 {
		rl.UnloadImage(img)
		clip_video_fail(v, "the window has no usable size")
		return
	}
	job := &v.encode
	job^ = {}
	job.img = img
	job.tick = c.ticks
	job.out_w, job.out_h = width, height
	job.quality = v.quality
	job.thread = thread.create_and_start_with_data(job, clip_video_encode_worker)
	if job.thread == nil {
		rl.UnloadImage(img)
		job.img = {}
		clip_video_fail(v, "the frame encoder couldn't be started")
		return
	}
	v.next_tick = c.ticks + v.step
}

// ---------------------------------------------------------------------------------
// JPEG and AVI

@(private = "file")
clip_jpeg_write :: proc "c" (ctx: rawptr, data: rawptr, size: cc.int) {
	context = runtime.default_context() // the append uses the array's own allocator
	if ctx == nil || data == nil || size <= 0 do return
	out := (^[dynamic]u8)(ctx)
	append(out, ..([^]u8)(data)[:int(size)])
}

// RGBA pixels made a baseline JPEG at `quality` (0..100). Allocated with `allocator`
// (context.allocator by default, so the caller frees it with delete); nil on failure.
clip_jpeg_encode_rgba :: proc(rgba: rawptr, width, height: int, quality := CLIP_VIDEO_QUALITY, allocator := context.allocator) -> []u8 {
	if rgba == nil || width <= 0 || height <= 0 do return nil
	out := make([dynamic]u8, 0, max(width * height / 2, 1024), allocator)
	ok := stbi.write_jpg_to_func(clip_jpeg_write, &out, cc.int(width), cc.int(height), 4, rgba, cc.int(quality))
	if ok == 0 || len(out) == 0 {
		delete(out)
		return nil
	}
	return out[:]
}

@(private = "file")
avi_u16 :: proc(out: []u8, at: int, value: u16) {
	out[at] = u8(value)
	out[at + 1] = u8(value >> 8)
}

@(private = "file")
avi_u32 :: proc(out: []u8, at: int, value: u32) {
	for i in 0 ..< 4 do out[at + i] = u8(value >> (8 * u32(i)))
}

@(private = "file")
avi_tag :: proc(out: []u8, at: int, tag: string) {
	copy(out[at:], tag)
}

CLIP_AVI_HDRL_BYTES :: 4 + (8 + 56) + (8 + 4 + (8 + 56) + (8 + 40)) // "hdrl", avih, LIST strl

// The bytes an AVI of `frames` takes: the two LISTs, the hdrl and each padded `00dc`.
clip_avi_size :: proc(frames: [][]u8) -> int {
	movi := 4 // "movi"
	for frame in frames do movi += 8 + len(frame) + (len(frame) & 1)
	return 12 + (8 + CLIP_AVI_HDRL_BYTES) + (8 + movi)
}

// The MJPEG AVI of `frames`: one `00dc` chunk a frame, no idx1. False inputs make nil.
clip_avi_encode :: proc(frames: [][]u8, width, height, fps: int, allocator := context.temp_allocator) -> []u8 {
	if len(frames) == 0 || width <= 0 || height <= 0 || fps <= 0 do return nil
	frame_count := len(frames)
	max_frame := 0
	movi := 4 // "movi"
	for frame in frames {
		if len(frame) == 0 do return nil
		if len(frame) > max_frame do max_frame = len(frame)
		movi += 8 + len(frame) + (len(frame) & 1)
	}
	total := 12 + (8 + CLIP_AVI_HDRL_BYTES) + (8 + movi)
	out := make([]u8, total, allocator)
	at := 0
	// RIFF AVI
	avi_tag(out, at, "RIFF"); at += 4
	avi_u32(out, at, u32(total - 8)); at += 4
	avi_tag(out, at, "AVI "); at += 4

	// LIST hdrl
	avi_tag(out, at, "LIST"); at += 4
	avi_u32(out, at, u32(CLIP_AVI_HDRL_BYTES)); at += 4
	avi_tag(out, at, "hdrl"); at += 4
	//   avih: MainAVIHeader, 56 bytes
	avi_tag(out, at, "avih"); at += 4
	avi_u32(out, at, 56); at += 4
	avi_u32(out, at, u32(1_000_000 / fps)); at += 4 // dwMicroSecPerFrame
	avi_u32(out, at, u32(max_frame * fps)); at += 4 // dwMaxBytesPerSec
	avi_u32(out, at, 0); at += 4 // dwPaddingGranularity
	avi_u32(out, at, 0); at += 4 // dwFlags: no index
	avi_u32(out, at, u32(frame_count)); at += 4 // dwTotalFrames
	avi_u32(out, at, 0); at += 4 // dwInitialFrames
	avi_u32(out, at, 1); at += 4 // dwStreams
	avi_u32(out, at, u32(max_frame)); at += 4 // dwSuggestedBufferSize
	avi_u32(out, at, u32(width)); at += 4 // dwWidth
	avi_u32(out, at, u32(height)); at += 4 // dwHeight
	for _ in 0 ..< 4 {
		avi_u32(out, at, 0) // dwReserved[4]
		at += 4
	}
	//   LIST strl
	avi_tag(out, at, "LIST"); at += 4
	avi_u32(out, at, u32(4 + (8 + 56) + (8 + 40))); at += 4
	avi_tag(out, at, "strl"); at += 4
	//     strh: AVIStreamHeader, 56 bytes: a `fps` MJPG video stream
	avi_tag(out, at, "strh"); at += 4
	avi_u32(out, at, 56); at += 4
	avi_tag(out, at, "vids"); at += 4 // fccType
	avi_tag(out, at, "MJPG"); at += 4 // fccHandler
	avi_u32(out, at, 0); at += 4 // dwFlags
	avi_u16(out, at, 0); at += 2 // wPriority
	avi_u16(out, at, 0); at += 2 // wLanguage
	avi_u32(out, at, 0); at += 4 // dwInitialFrames
	avi_u32(out, at, 1); at += 4 // dwScale
	avi_u32(out, at, u32(fps)); at += 4 // dwRate: rate / scale frames a second
	avi_u32(out, at, 0); at += 4 // dwStart
	avi_u32(out, at, u32(frame_count)); at += 4 // dwLength
	avi_u32(out, at, u32(max_frame)); at += 4 // dwSuggestedBufferSize
	avi_u32(out, at, 0xFFFFFFFF); at += 4 // dwQuality: default
	avi_u32(out, at, 0); at += 4 // dwSampleSize
	avi_u16(out, at, 0); at += 2 // rcFrame.left
	avi_u16(out, at, 0); at += 2 // rcFrame.top
	avi_u16(out, at, u16(width)); at += 2 // rcFrame.right
	avi_u16(out, at, u16(height)); at += 2 // rcFrame.bottom
	//     strf: BITMAPINFOHEADER, 40 bytes: 24-bit MJPG
	avi_tag(out, at, "strf"); at += 4
	avi_u32(out, at, 40); at += 4
	avi_u32(out, at, 40); at += 4 // biSize
	avi_u32(out, at, u32(i32(width))); at += 4 // biWidth
	avi_u32(out, at, u32(i32(height))); at += 4 // biHeight
	avi_u16(out, at, 1); at += 2 // biPlanes
	avi_u16(out, at, 24); at += 2 // biBitCount
	avi_tag(out, at, "MJPG"); at += 4 // biCompression
	avi_u32(out, at, u32(width * height * 3)); at += 4 // biSizeImage
	avi_u32(out, at, 0); at += 4 // biXPelsPerMeter
	avi_u32(out, at, 0); at += 4 // biYPelsPerMeter
	avi_u32(out, at, 0); at += 4 // biClrUsed
	avi_u32(out, at, 0); at += 4 // biClrImportant

	// LIST movi: 00dc chunks, each padded to an even length
	avi_tag(out, at, "LIST"); at += 4
	avi_u32(out, at, u32(movi)); at += 4
	avi_tag(out, at, "movi"); at += 4
	for frame in frames {
		avi_tag(out, at, "00dc"); at += 4
		avi_u32(out, at, u32(len(frame))); at += 4
		copy(out[at:], frame)
		at += len(frame)
		if len(frame) & 1 != 0 {
			out[at] = 0
			at += 1
		}
	}
	return out
}

// The frames an AVI for a segment of `segment_ticks` ending at `segment_end` covers:
// the demo's last min(segment_ticks, window_ticks) ticks on the clip's grid (its step),
// each slot the captured frame nearest its tick (a skipped frame repeats its neighbour,
// an early tie the earlier frame), and those before the segment's start not used.
// `start_tick` is the first slot, at or after the segment's begin; the returned slices
// point into the video's frames. False if no frame falls in the window, or the clip has
// no preset's step set.
clip_video_pick :: proc(v: ^Clip_Video, segment_end, segment_ticks, window_ticks: u32, allocator := context.temp_allocator) -> (frames: [][]u8, start_tick: u32, ok: bool) {
	step := v.step
	if len(v.frames) == 0 || segment_ticks == 0 || window_ticks == 0 || step == 0 do return nil, 0, false
	begin_tick := segment_end - segment_ticks // the selected segment's first tick
	span := min(segment_ticks, window_ticks)
	count := int(span / step)
	if count == 0 {
		// A segment shorter than one frame interval still gets its last frame.
		count = 1
		start_tick = segment_end - min(segment_ticks, step)
	} else {
		start_tick = segment_end - u32(count) * step
	}
	if start_tick < begin_tick do start_tick = begin_tick
	out := make([][]u8, count, allocator)
	for i in 0 ..< count {
		slot := start_tick + u32(i) * step
		chosen := -1
		best := u32(max(u32))
		for frame, index in v.frames {
			if frame.tick < begin_tick do continue
			if frame.tick > segment_end do break
			diff := frame.tick - slot if frame.tick >= slot else slot - frame.tick
			if chosen < 0 || diff < best {
				chosen = index
				best = diff
			}
		}
		if chosen < 0 do return nil, 0, false
		out[i] = v.frames[chosen].data
	}
	return out, start_tick, true
}

// The MJPEG AVI of the selected segment written at `avi_path` (beside its demo): the
// last min(segment, window) seconds at the clip's fps, reduced from the start if the AVI
// would pass CLIP_VIDEO_MAX_BYTES. False, with nothing written, when there is no video
// to write (or the clip has no preset set).
clip_write_video :: proc(c: ^Clips, avi_path: string, began, ticks, window_ticks: u32) -> (frames: int, ok: bool) {
	v := &c.video
	if v.failed || len(v.frames) == 0 || v.width <= 0 || v.height <= 0 do return 0, false
	if ticks == 0 || window_ticks == 0 || v.fps <= 0 || v.step == 0 do return 0, false
	selected, _, picked := clip_video_pick(v, began + ticks, ticks, window_ticks, context.temp_allocator)
	if !picked do return 0, false
	for len(selected) > 1 && clip_avi_size(selected) > CLIP_VIDEO_MAX_BYTES {
		selected = selected[1:] // the oldest frame goes: the video starts later
	}
	if clip_avi_size(selected) > CLIP_VIDEO_MAX_BYTES do return 0, false
	avi := clip_avi_encode(selected, v.width, v.height, v.fps)
	if len(avi) == 0 do return 0, false
	_ = os.make_directory_all(filepath.dir(avi_path))
	if !utils.write_file(avi_path, avi) {
		log.warnf("clip video: could not write %s", avi_path)
		return 0, false
	}
	return len(selected), true
}
