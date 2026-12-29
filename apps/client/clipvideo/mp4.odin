package clipvideo

// Encoding a clip's video into an MP4 in the game itself, without ffmpeg: the MJPEG AVI
// the client renders (and the editor cuts) and its voice and game-audio WAVs become
// H.264 Constrained Baseline + AAC-LC, with the moov atom first for web playback.
//
// The encoder itself is third_party/clipmp4 (minih264 + minimp4 + vo-aacenc), linked as
// a static library: a player installs no codec. This file is the Odin side:
//
//   mp4_encode_begin   reads the AVI and mixes the WAVs into 48 kHz stereo
//   mp4_encode_step    decodes and feeds one video frame and the audio under it
//   mp4_encode_destroy lets go of an unfinished encode (cancel, or a failed start)
//
// The caller drives the steps (one per frame keeps the progress display alive and lets
// the user cancel), and reads Mp4_Encode.frame / frame_count for progress. The video's
// width and height are padded up to multiples of 16 with black if the AVI's aren't
// (old clips and some presets), as H.264 requires; the MP4 therefore has those padded
// dimensions.

import "core:c"
import "core:math"
import "core:os"
import "core:strings"

import stbi "vendor:stb/image"

import "../../../core/utils"

CLIPMP4_AUDIO_RATE :: 48000
CLIPMP4_AUDIO_BITRATE :: 128000

when ODIN_OS == .Windows {
	foreign import clipmp4_lib "system:clipmp4.lib"
} else {
	foreign import clipmp4_lib "system:clipmp4"
}

ClipMp4 :: struct {}

@(default_calling_convention = "c")
foreign clipmp4_lib {
	clipmp4_open :: proc(path: cstring, width, height, fps, video_kbps, audio_kbps, sample_rate, channels: c.int) -> ^ClipMp4 ---
	clipmp4_add_frame :: proc(m: ^ClipMp4, rgba: [^]u8, stride: c.int) -> c.int ---
	clipmp4_add_audio :: proc(m: ^ClipMp4, pcm: [^]i16, frames: c.int) -> c.int ---
	clipmp4_finish :: proc(m: ^ClipMp4) -> c.int ---
	clipmp4_close :: proc(m: ^ClipMp4) ---
	clipmp4_error :: proc(m: ^ClipMp4) -> cstring ---
}

Mp4_Encode_Stage :: enum {
	Idle,
	Encoding,
	Done,
	Failed,
}

Mp4_Encode :: struct {
	stage:       Mp4_Encode_Stage,
	handle:      ^ClipMp4,
	avi_data:    []u8, // owned; avi.frames point into it
	avi:         AVI_Info,
	frame:       int,
	frame_count: int,
	fps:         int,
	width:       int, // H.264's size: the AVI's rounded up to multiples of 16
	height:      int,
	padded:      []u8, // RGBA the decoded frame is copied into when padded; owned
	audio:       []i16, // interleaved 48 kHz stereo; owned
	audio_pos:   int, // frames of `audio` fed to the encoder
	error:       utils.Short_String(240),
}

@(private = "file")
mp4_error :: proc(enc: ^Mp4_Encode, text: string) {
	utils.short_string_set(&enc.error, text)
}

// Free the encoder and everything the encode holds. Safe on an idle or finished one;
// the error message, if any, is left for the caller to read first.
mp4_encode_release :: proc(enc: ^Mp4_Encode) {
	if enc.handle != nil {
		clipmp4_close(enc.handle)
		enc.handle = nil
	}
	if enc.avi_data != nil {
		avi_info_destroy(&enc.avi, context.allocator)
		delete(enc.avi_data)
		enc.avi_data = nil
	}
	delete(enc.padded)
	enc.padded = nil
	delete(enc.audio)
	enc.audio = nil
}

mp4_encode_destroy :: proc(enc: ^Mp4_Encode) {
	if enc == nil do return
	mp4_encode_release(enc)
	enc^ = {}
}

@(private = "file")
mp4_fail :: proc(enc: ^Mp4_Encode, text: string) -> Mp4_Encode_Stage {
	mp4_error(enc, text)
	mp4_encode_release(enc)
	enc.stage = .Failed
	return .Failed
}

@(private = "file")
mp4_fail_c :: proc(enc: ^Mp4_Encode, what: string) -> Mp4_Encode_Stage {
	msg := string(clipmp4_error(enc.handle))
	if msg == "" do msg = what
	utils.short_string_set(&enc.error, msg)
	mp4_encode_release(enc)
	enc.stage = .Failed
	return .Failed
}

// `width` and `height` rounded up to multiples of 16 (H.264's macroblock size), at least
// 16. The wrapper refuses anything else.
mp4_pad16 :: proc(width, height: int) -> (w, h: int) {
	if width <= 0 || height <= 0 do return 0, 0
	w = ((width + 15) / 16) * 16
	h = ((height + 15) / 16) * 16
	return
}

// Read `avi_path`, its optional voice and game WAVs, and start an MP4 at `mp4_path`.
// `video_kbps` is the H.264 rate-control target. False with `enc.error` set when
// anything can't be read, parsed or started; `enc` is left idle on failure.
mp4_encode_begin :: proc(enc: ^Mp4_Encode, mp4_path, avi_path, voice_path, game_path: string, video_kbps: int) -> bool {
	if enc == nil do return false
	mp4_encode_destroy(enc)
	if mp4_path == "" || avi_path == "" {
		mp4_error(enc, "no video to encode")
		enc.stage = .Failed
		return false
	}

	avi_data, err := os.read_entire_file(avi_path, context.allocator)
	if err != nil || len(avi_data) == 0 {
		delete(avi_data)
		mp4_error(enc, "the clip's .avi video couldn't be read")
		enc.stage = .Failed
		return false
	}
	info, parsed := parse_avi(avi_data)
	if !parsed || len(info.frames) == 0 {
		delete(avi_data)
		mp4_error(enc, "the clip's .avi video couldn't be parsed")
		enc.stage = .Failed
		return false
	}
	fps := int(math.round(info.fps))
	if (fps != 15 && fps != 20 && fps != 30) || abs(info.fps - f64(fps)) > 0.001 {
		avi_info_destroy(&info, context.allocator)
		delete(avi_data)
		mp4_error(enc, "the clip's frame rate isn't 15, 20 or 30 fps")
		enc.stage = .Failed
		return false
	}
	width, height := mp4_pad16(info.width, info.height)
	if width <= 0 || height <= 0 || width > 4096 || height > 4096 {
		avi_info_destroy(&info, context.allocator)
		delete(avi_data)
		mp4_error(enc, "the clip's video size can't be encoded")
		enc.stage = .Failed
		return false
	}

	duration := f64(len(info.frames)) / f64(fps)
	voice_samples, voice_rate := mp4_read_wav(voice_path)
	game_samples, game_rate := mp4_read_wav(game_path)
	voice_aligned := tail_align_stereo(voice_samples, voice_rate, duration)
	game_aligned := tail_align_stereo(game_samples, game_rate, duration)
	mixed := mix_audio_stereo(voice_aligned, game_aligned, voice_rate, game_rate, CLIPMP4_AUDIO_RATE,
		audio_frame_count(duration), context.allocator)
	delete(voice_samples)
	delete(game_samples)

	path_c := strings.clone_to_cstring(mp4_path, context.temp_allocator)
	handle := clipmp4_open(path_c, c.int(width), c.int(height), c.int(fps), c.int(video_kbps),
		c.int(CLIPMP4_AUDIO_BITRATE), c.int(CLIPMP4_AUDIO_RATE), 2)
	if handle == nil {
		delete(mixed)
		avi_info_destroy(&info, context.allocator)
		delete(avi_data)
		mp4_error(enc, "the MP4 encoder couldn't start")
		enc.stage = .Failed
		return false
	}
	enc.stage = .Encoding
	enc.handle = handle
	enc.avi_data = avi_data
	enc.avi = info
	enc.frame = 0
	enc.frame_count = len(info.frames)
	enc.fps = fps
	enc.width, enc.height = width, height
	enc.audio = mixed
	enc.audio_pos = 0
	if info.width != width || info.height != height {
		enc.padded = make([]u8, width * height * 4)
	}
	return true
}

// A WAV decoded to interleaved stereo, or none when the path is empty or the file is
// missing/unreadable/not 16-bit PCM. The caller owns the samples.
@(private = "file")
mp4_read_wav :: proc(path: string) -> (samples: []i16, rate: int) {
	if path == "" do return nil, 0
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || len(data) == 0 do return nil, 0
	decoded, wav_rate, ok := wav_decode_stereo(data, context.allocator)
	if !ok do return nil, 0
	return decoded, wav_rate
}

// One video frame and the audio under it. Returns .Encoding while more frames remain,
// .Done when the last frame has been written and the MP4 finished, or .Failed with
// `enc.error` set. Calling it after .Done/.Failed returns that stage.
mp4_encode_step :: proc(enc: ^Mp4_Encode) -> Mp4_Encode_Stage {
	if enc == nil do return .Failed
	if enc.stage != .Encoding do return enc.stage
	if enc.frame >= enc.frame_count {
		// Shouldn't happen: every frame is stepped through. Finish what is there.
		if clipmp4_finish(enc.handle) != 0 do return mp4_fail_c(enc, "finishing the MP4 failed")
		clipmp4_close(enc.handle)
		enc.handle = nil
		enc.stage = .Done
		return .Done
	}

	pixels, frame_w, frame_h, decoded := decode_jpeg(enc.avi.frames[enc.frame])
	if !decoded do return mp4_fail(enc, "a video frame couldn't be decoded")
	defer stbi.image_free(raw_data(pixels))
	if frame_w > enc.width || frame_h > enc.height {
		return mp4_fail(enc, "a video frame is larger than its clip's declared size")
	}

	rgba := raw_data(pixels)
	stride := frame_w * 4
	if enc.padded != nil {
		// Zero the padding, then copy the decoded frame's rows. The padding around an
		// old clip's odd size stays black.
		for &b in enc.padded do b = 0
		for row in 0 ..< frame_h {
			copy(enc.padded[row * enc.width * 4:], pixels[row * stride:][:frame_w * 4])
		}
		rgba = raw_data(enc.padded)
		stride = enc.width * 4
	}
	if clipmp4_add_frame(enc.handle, rgba, c.int(stride)) != 0 {
		return mp4_fail_c(enc, "a video frame couldn't be encoded")
	}

	// Audio for the video shown so far: one frame's worth per video frame. The mixed
	// track is exactly as long as the video, so this ends together.
	target := int(i64(enc.frame + 1) * CLIPMP4_AUDIO_RATE / i64(enc.fps))
	total_audio := len(enc.audio) / 2
	if target > total_audio do target = total_audio
	if target > enc.audio_pos {
		feed := target - enc.audio_pos
		if clipmp4_add_audio(enc.handle, raw_data(enc.audio[enc.audio_pos * 2:]), c.int(feed)) != 0 {
			return mp4_fail_c(enc, "the clip's audio couldn't be encoded")
		}
		enc.audio_pos = target
	}

	enc.frame += 1
	if enc.frame < enc.frame_count do return .Encoding
	if clipmp4_finish(enc.handle) != 0 do return mp4_fail_c(enc, "finishing the MP4 failed")
	clipmp4_close(enc.handle)
	enc.handle = nil
	enc.stage = .Done
	return .Done
}
