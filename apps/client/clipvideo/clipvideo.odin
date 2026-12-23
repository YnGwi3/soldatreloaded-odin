package clipvideo

// A windowed player for a clip's video: the MJPEG AVI the game writes beside a clip's
// demo, with its voice WAV and the game's own audio WAV mixed and played under it. The
// platform stores and serves the three files; a local clip has them in demos/.
//
//   player_open          reads the AVI and the two WAVs whole, parses the frames and
//                        the audio, makes the texture from the first frame and starts
//                        playing; voice and game paths may be "" or missing
//   player_update        once a rendered frame: feeds the raylib audio stream and moves
//                        the clock on, decoding the frame the clock has reached; at the
//                        end the last frame is held and the audio finishes
//   player_draw          the current frame letterboxed in the rect over black, with a
//                        slim progress bar along its bottom; window pixels, no input
//   player_toggle_pause  pauses/resumes the clock and the stream together; after the
//                        end it starts the clip again
//   player_close         stops the audio, unloads the texture and frees everything; safe
//                        when not open or called twice
//
// The clock is monotonic (core:time's tick clock), started at open, restart or resume,
// so the video follows the sound and not the frame rate. A frame is shown for each
// 1/fps of it. Frames are decoded lazily by stb_image (vendor:stb/image, as the game's
// own textures are) into one raylib texture (the first at open; a frame that fails to
// decode is tried once and the previous one stays up). Audio is one 48 kHz mono s16
// track mixed from the voice (1.0) and the game (0.9) tracks and capped to the video's
// length, streamed through raylib's AudioStream 4096 frames at a time. A clip's AVI is
// the tail of its demo (at most its last 30 s)
// while the WAVs cover the whole segment: a track longer than the video is tail-aligned
// to it (tail_align_track), so a 60 s clip's last 30 s play with their own sound.
// Everything is on the main thread: the texture and the stream are raylib's and are
// made, fed and freed there.
//
// No audio device is fine: the stream isn't made and the video plays silent. A device
// that isn't ready when the player opens leaves the clip silent (the game opens its
// audio device before its menus). Only a window/GL context is needed beyond that, for
// the texture; the pure helpers in avi.odin and audio.odin open nothing.
//
// On a Player, only `show_progress` is meant for callers; the rest is the player's.

import "core:c"
import "core:log"
import "core:math"
import "core:os"
import "core:time"

import rl "vendor:raylib"
import stbi "vendor:stb/image"

CLIPVIDEO_CHUNK :: 4096 // frames in one raylib stream sub-buffer, as the demos' voice uses
CLIPVIDEO_MAX_AVI_BYTES :: 128 << 20 // a clip video bigger than this is refused unread
CLIPVIDEO_MAX_WAV_BYTES :: 64 << 20 // and a soundtrack file too

Player :: struct {
	// Caller-facing: draw the slim progress bar in player_draw (on when opened).
	show_progress: bool,

	open:   bool,
	paused: bool,
	ended:  bool,

	// The video.
	avi_data:       []u8, // the AVI file's bytes, owned; avi.frames point into it
	avi:            AVI_Info,
	texture:        rl.Texture2D,
	tex_width:      int,
	tex_height:     int,
	shown_frame:    int, // the frame the texture holds, -1 before the first
	attempted_frame: int, // the last frame decode tried, -1 none: a bad frame is tried once

	// The clock: `position` at `clock_start` while clock_on, else the paused/ended
	// position.
	duration:    f64, // seconds
	position:    f64, // seconds
	clock_start: time.Tick,
	clock_on:    bool,

	// The audio: the mixed 48 kHz mono track and the stream it is fed to.
	audio:         []i16, // owned
	stream:        rl.AudioStream,
	stream_ok:     bool,
	audio_started: bool,
	audio_paused:  bool,
	audio_cursor:  int, // next mixed sample to queue
}

// ---------------------------------------------------------------------------------
// Opening and closing

// The clip at `avi_path` opened and playing: the AVI read and parsed, its first frame
// decoded into the texture, the voice WAV at `voice_wav_path` and the game's audio WAV
// at `game_wav_path` (each optional: "" or a missing file is no track) mixed into the
// soundtrack. An already open Player is closed first. False, with the player left
// closed, when the AVI can't be read or parsed, has no frames, or its first frame
// can't be decoded (or the texture can't be made: a window/GL context is needed).
player_open :: proc(p: ^Player, avi_path, voice_wav_path, game_wav_path: string) -> bool {
	if p == nil do return false
	player_close(p)
	if avi_path == "" do return false
	data, err := os.read_entire_file(avi_path, context.allocator)
	if err != nil || len(data) == 0 {
		delete(data)
		return false
	}
	if len(data) > CLIPVIDEO_MAX_AVI_BYTES {
		log.warnf("clipvideo: %s is too large to be a clip video", avi_path)
		delete(data)
		return false
	}
	info, parsed := parse_avi(data)
	if !parsed {
		delete(data)
		return false
	}
	pixels, frame_w, frame_h, decoded := decode_jpeg(info.frames[0])
	if !decoded {
		log.warnf("clipvideo: couldn't decode the first frame of %s (is stb_image built with JPEG support?)", avi_path)
		avi_info_destroy(&info)
		delete(data)
		return false
	}
	texture := rl.LoadTextureFromImage(image_view(pixels, frame_w, frame_h))
	stbi.image_free(raw_data(pixels))
	if !rl.IsTextureValid(texture) {
		avi_info_destroy(&info)
		delete(data)
		return false
	}
	rl.SetTextureFilter(texture, .BILINEAR)

	p.avi_data = data
	p.avi = info
	p.texture = texture
	p.tex_width = int(texture.width)
	p.tex_height = int(texture.height)
	p.shown_frame = 0
	p.attempted_frame = 0
	p.duration = info.duration
	p.position = 0
	p.ended = false
	p.paused = false
	p.show_progress = true
	p.clock_start = time.tick_now()
	p.clock_on = true
	p.open = true

	// The voice and the game's sounds mixed into one track as long as the video; no
	// device or no stream leaves the clip silent without failing the open. The AVI is
	// the clip's tail while the WAVs cover the whole demo segment, so a track longer
	// than the video starts that much into itself (tail-aligned to the video's end).
	frames := audio_frame_count(p.duration)
	voice_all, voice_rate := load_wav_track(voice_wav_path)
	defer delete(voice_all)
	game_all, game_rate := load_wav_track(game_wav_path)
	defer delete(game_all)
	voice := tail_align_track(voice_all, voice_rate, p.duration)
	game := tail_align_track(game_all, game_rate, p.duration)
	if frames > 0 && (len(voice) > 0 || len(game) > 0) && rl.IsAudioDeviceReady() {
		mixed := mix_audio(voice, game, voice_rate, game_rate, CLIPVIDEO_RATE, frames)
		if len(mixed) > 0 {
			rl.SetAudioStreamBufferSizeDefault(CLIPVIDEO_CHUNK)
			stream := rl.LoadAudioStream(CLIPVIDEO_RATE, 16, 1)
			if rl.IsAudioStreamValid(stream) {
				rl.SetAudioStreamVolume(stream, 1.0)
				p.stream = stream
				p.stream_ok = true
				p.audio = mixed
			} else {
				delete(mixed)
			}
		} else {
			delete(mixed)
		}
	}
	audio_restart(p)
	return true
}

// The player let go: the stream stopped and unloaded, the texture unloaded, the AVI and
// mixed audio freed. Safe when nothing is open, so a modal can always close it.
player_close :: proc(p: ^Player) {
	if p == nil do return
	if audio_usable(p) {
		// raylib's StopAudioStream resets only a playing, unpaused buffer.
		rl.ResumeAudioStream(p.stream)
		rl.StopAudioStream(p.stream)
		rl.UnloadAudioStream(p.stream)
	}
	if p.texture.id != 0 do rl.UnloadTexture(p.texture)
	delete(p.audio)
	if p.avi_data != nil {
		avi_info_destroy(&p.avi)
		delete(p.avi_data)
	}
	p^ = {}
}

// ---------------------------------------------------------------------------------
// Playback

// Once a rendered frame, before player_draw: the clock's frame decoded and put on the
// texture, and the audio stream kept fed. At the end the last frame is held, the
// position is the duration and the audio is left to finish. Safe when not open.
player_update :: proc(p: ^Player) {
	if p == nil || !p.open do return
	if p.ended || p.paused do return
	pos := playback_position(p)
	if pos >= p.duration {
		end_playback(p)
		return
	}
	index := frame_index_at(p, pos)
	if p.shown_frame != index do show_frame(p, index)
	audio_feed(p)
}

// The current frame letterboxed in `rect` (window pixels): the rect filled black, the
// frame fitted inside it with its aspect kept and centred, and, when show_progress is
// on, a slim progress bar along the rect's bottom. Draws nothing when not open or the
// rect is empty; touches no input and changes no raylib state beyond its own batch.
player_draw :: proc(p: ^Player, rect: rl.Rectangle) {
	if p == nil || !p.open do return
	if rect.width <= 0 || rect.height <= 0 do return
	rl.DrawRectangleRec(rect, rl.BLACK)
	if p.texture.id != 0 && p.tex_width > 0 && p.tex_height > 0 {
		source := rl.Rectangle{0, 0, f32(p.tex_width), f32(p.tex_height)}
		scale := min(rect.width / source.width, rect.height / source.height)
		width := source.width * scale
		height := source.height * scale
		dest := rl.Rectangle{
			x      = rect.x + (rect.width - width) / 2,
			y      = rect.y + (rect.height - height) / 2,
			width  = width,
			height = height,
		}
		rl.DrawTexturePro(p.texture, source, dest, {}, 0, rl.WHITE)
	}
	if p.show_progress && p.duration > 0 {
		bar_h := clamp(rect.height * 0.01, 2, 6)
		bar := rl.Rectangle{rect.x, rect.y + rect.height - bar_h, rect.width, bar_h}
		rl.DrawRectangleRec(bar, rl.Color{0, 0, 0, 150})
		progress := f32(clamp(playback_position(p) / p.duration, 0, 1))
		if progress > 0 {
			rl.DrawRectangleRec({bar.x, bar.y, bar.width * progress, bar.height}, rl.Color{255, 255, 255, 230})
		}
	}
}

// Pause/resume: the clock and the audio stream stop and go on together. After the end
// it starts the clip again from the beginning.
player_toggle_pause :: proc(p: ^Player) {
	if p == nil || !p.open do return
	if p.ended {
		player_restart(p)
		return
	}
	if p.paused {
		p.paused = false
		p.position = clamp(p.position, 0, p.duration)
		p.clock_start = time.tick_now()
		p.clock_on = true
		audio_resume(p)
		return
	}
	pos := playback_position(p)
	if pos >= p.duration {
		end_playback(p)
		player_restart(p)
		return
	}
	p.position = clamp(pos, 0, p.duration)
	p.clock_on = false
	p.paused = true
	audio_pause(p)
}

// Start the clip again from its first frame and the first sample of its audio, playing.
player_restart :: proc(p: ^Player) {
	if p == nil || !p.open do return
	p.position = 0
	p.clock_start = time.tick_now()
	p.clock_on = true
	p.ended = false
	p.paused = false
	p.attempted_frame = -1
	if p.shown_frame != 0 do show_frame(p, 0)
	audio_restart(p)
}

// Whether the clip is playing now: open, not paused, not ended.
player_playing :: proc(p: ^Player) -> bool {
	if p == nil || !p.open || p.paused || p.ended do return false
	return playback_position(p) < p.duration
}

// Where playback is, in seconds from the clip's start (the duration once ended).
player_position :: proc(p: ^Player) -> f32 {
	if p == nil || !p.open do return 0
	return f32(clamp(playback_position(p), 0, p.duration))
}

// How long the clip runs, in seconds: its video's length.
player_duration :: proc(p: ^Player) -> f32 {
	if p == nil || !p.open do return 0
	return f32(p.duration)
}

// Whether a clip is open in the player.
player_is_open :: proc(p: ^Player) -> bool {
	return p != nil && p.open
}

// Whether playback is paused (the clock stopped before the end).
player_paused :: proc(p: ^Player) -> bool {
	return p != nil && p.open && p.paused && !p.ended
}

// Whether playback reached the end and holds the last frame.
player_ended :: proc(p: ^Player) -> bool {
	return p != nil && p.open && p.ended
}

// ---------------------------------------------------------------------------------
// The clock and the frames

// `position` plus the time the clock has run since it started, in seconds.
@(private = "file")
playback_position :: proc(p: ^Player) -> f64 {
	pos := p.position
	if p.clock_on do pos += time.duration_seconds(time.tick_since(p.clock_start))
	return pos
}

// The frame on show at `pos`: 0 for the first 1/fps, 0..count-1 in all.
@(private = "file")
frame_index_at :: proc(p: ^Player, pos: f64) -> int {
	count := len(p.avi.frames)
	if count <= 0 || p.avi.fps <= 0 do return 0
	index := int(math.floor(pos * p.avi.fps))
	if index < 0 do index = 0
	if index >= count do index = count - 1
	return index
}

// The end: the clock stops at the duration, the last frame is put up and the audio is
// finished. The state stays `open`: the last frame is held until close or restart.
@(private = "file")
end_playback :: proc(p: ^Player) {
	p.position = p.duration
	p.clock_on = false
	p.ended = true
	p.paused = false
	if len(p.avi.frames) > 0 do show_frame(p, len(p.avi.frames) - 1)
	audio_finish(p)
}

// A JPEG decoded by stb to straight RGBA pixels, row by row from the top, and its size.
// The pixels are stb's allocation (the game's texture loader decodes its images the
// same way): free them with stbi.image_free(raw_data(pixels)). An empty or undecodable
// JPEG is false with no pixels.
decode_jpeg :: proc(jpeg: []u8) -> (pixels: []u8, width, height: int, ok: bool) {
	if len(jpeg) == 0 do return nil, 0, 0, false
	w, h, channels: c.int
	p := stbi.load_from_memory(raw_data(jpeg), c.int(len(jpeg)), &w, &h, &channels, 4)
	if p == nil || w <= 0 || h <= 0 {
		if p != nil do stbi.image_free(p)
		return nil, 0, 0, false
	}
	return p[:int(w) * int(h) * 4], int(w), int(h), true
}

// The raylib image view of `pixels` for LoadTextureFromImage to upload to the GPU (it
// copies them; the pixels stay the caller's).
@(private = "file")
image_view :: proc(pixels: []u8, width, height: int) -> rl.Image {
	return {
		data    = raw_data(pixels),
		width   = c.int(width),
		height  = c.int(height),
		mipmaps = 1,
		format  = .UNCOMPRESSED_R8G8B8A8,
	}
}

// Frame `index` put on the texture, decoded unless it is the frame already there. A
// frame that doesn't decode is tried once and the frame before stays up; the next
// frame is tried as usual.
@(private = "file")
show_frame :: proc(p: ^Player, index: int) {
	if p.texture.id == 0 || index < 0 || index >= len(p.avi.frames) do return
	if p.shown_frame == index || p.attempted_frame == index do return
	p.attempted_frame = index
	pixels, frame_w, frame_h, ok := decode_jpeg(p.avi.frames[index])
	if !ok do return
	defer stbi.image_free(raw_data(pixels))
	if frame_w == p.tex_width && frame_h == p.tex_height {
		rl.UpdateTexture(p.texture, raw_data(pixels))
	} else {
		// A frame of another size: the texture is remade for it.
		texture := rl.LoadTextureFromImage(image_view(pixels, frame_w, frame_h))
		if !rl.IsTextureValid(texture) do return
		rl.SetTextureFilter(texture, .BILINEAR)
		rl.UnloadTexture(p.texture)
		p.texture = texture
		p.tex_width = frame_w
		p.tex_height = frame_h
	}
	p.shown_frame = index
}

// ---------------------------------------------------------------------------------
// The audio

// Whether the stream can be fed or controlled now: it was made, and the audio device
// and the stream are still there.
@(private = "file")
audio_usable :: proc(p: ^Player) -> bool {
	return p.stream_ok && rl.IsAudioDeviceReady() && rl.IsAudioStreamValid(p.stream)
}

// WAV at `path` decoded to mono samples and their rate; none when the path is empty,
// the file missing, too big or not a 16-bit PCM WAV (the last logged).
@(private = "file")
load_wav_track :: proc(path: string, allocator := context.allocator) -> (samples: []i16, rate: int) {
	if path == "" do return nil, 0
	data, err := os.read_entire_file(path, allocator)
	if err != nil do return nil, 0
	defer delete(data, allocator)
	if len(data) == 0 do return nil, 0
	if len(data) > CLIPVIDEO_MAX_WAV_BYTES {
		log.warnf("clipvideo: %s is too large to be a clip soundtrack", path)
		return nil, 0
	}
	decoded, decoded_rate, ok := wav_decode(data, allocator)
	if !ok {
		log.warnf("clipvideo: %s is not a 16-bit PCM WAV; playing without it", path)
		return nil, 0
	}
	return decoded, decoded_rate
}

// The next buffers from the mixed track queued, the last ones padded with silence;
// nothing once all of it is queued. Each update feeds as many as raylib has processed.
@(private = "file")
audio_feed :: proc(p: ^Player) {
	if !audio_usable(p) || p.paused || p.ended do return
	if p.audio_cursor >= len(p.audio) do return
	chunk: [CLIPVIDEO_CHUNK]i16
	for rl.IsAudioStreamProcessed(p.stream) {
		for i in 0 ..< CLIPVIDEO_CHUNK {
			at := p.audio_cursor + i
			chunk[i] = p.audio[at] if at < len(p.audio) else 0
		}
		rl.UpdateAudioStream(p.stream, &chunk[0], CLIPVIDEO_CHUNK)
		if p.audio_cursor < len(p.audio) {
			p.audio_cursor += min(CLIPVIDEO_CHUNK, len(p.audio) - p.audio_cursor)
		}
		if p.audio_cursor >= len(p.audio) do break
	}
}

// The stream started at the track's first sample: raylib's PlayAudioStream resets the
// buffers and the cursor, and both sub-buffers are filled at once.
@(private = "file")
audio_restart :: proc(p: ^Player) {
	if !audio_usable(p) do return
	p.audio_cursor = 0
	p.audio_started = false
	p.audio_paused = false
	rl.PlayAudioStream(p.stream)
	p.audio_started = true
	audio_feed(p)
}

@(private = "file")
audio_pause :: proc(p: ^Player) {
	if !audio_usable(p) || !p.audio_started || p.audio_paused do return
	rl.PauseAudioStream(p.stream)
	p.audio_paused = true
}

@(private = "file")
audio_resume :: proc(p: ^Player) {
	if !audio_usable(p) || !p.audio_started || !p.audio_paused do return
	rl.ResumeAudioStream(p.stream)
	p.audio_paused = false
	audio_feed(p)
}

// At the end: normally the whole track is already queued, so raylib plays its tail out
// and falls silent. If the clock got ahead of the feeder (a long frame, a stall), the
// stream is stopped rather than left to play past the video.
@(private = "file")
audio_finish :: proc(p: ^Player) {
	if !audio_usable(p) do return
	if p.audio_cursor < len(p.audio) {
		rl.ResumeAudioStream(p.stream)
		rl.StopAudioStream(p.stream)
		p.audio_started = false
		p.audio_paused = false
	}
}
