package client_test

// The offline clip video encoder (apps/client/clipvideo/mp4.odin) and the same-page
// stereo soundtrack helpers: an AVI of JPEG frames and WAV tracks become an H.264/AAC
// MP4 with ftyp first, moov before mdat (faststart), both tracks and the padded frame
// size; the WAV reader keeps stereo and duplicates mono, and the stereo mixer resamples
// and applies the voice/game gains. No window, GPU or audio device is opened here: the
// encoder is the statically linked C library (third_party/clipmp4).

import "core:os"
import "core:strings"
import "core:testing"

import clipvideo "../../apps/client/clipvideo"
import match "../../apps/client/match"
import utils "../../core/utils"

@(private = "file")
mp4_put_u16 :: proc(out: []u8, at: int, v: u16) {
	out[at], out[at + 1] = u8(v), u8(v >> 8)
}

@(private = "file")
mp4_put_u32 :: proc(out: []u8, at: int, v: u32) {
	for i in 0 ..< 4 do out[at + i] = u8(v >> (8 * u32(i)))
}

@(private = "file")
mp4_u32_be :: proc(data: []u8, at: int) -> u32 {
	return u32(data[at]) << 24 | u32(data[at + 1]) << 16 | u32(data[at + 2]) << 8 | u32(data[at + 3])
}

@(private = "file")
mp4_u16_be :: proc(data: []u8, at: int) -> int {
	return int(data[at]) << 8 | int(data[at + 1])
}

// A 16-bit PCM WAV of `samples` at `rate`, channels 1 or 2. The caller owns it.
@(private = "file")
mp4_wav :: proc(samples: []i16, rate, channels: int) -> []u8 {
	data_size := len(samples) * 2
	out := make([]u8, 44 + data_size)
	copy(out[0:], "RIFF")
	mp4_put_u32(out, 4, u32(36 + data_size))
	copy(out[8:], "WAVE")
	copy(out[12:], "fmt ")
	mp4_put_u32(out, 16, 16)
	mp4_put_u16(out, 20, 1)
	mp4_put_u16(out, 22, u16(channels))
	mp4_put_u32(out, 24, u32(rate))
	mp4_put_u32(out, 28, u32(rate * channels * 2))
	mp4_put_u16(out, 32, u16(channels * 2))
	mp4_put_u16(out, 34, 16)
	copy(out[36:], "data")
	mp4_put_u32(out, 40, u32(data_size))
	for v, i in samples {
		bits := u16(v)
		out[44 + 2 * i] = u8(bits)
		out[44 + 2 * i + 1] = u8(bits >> 8)
	}
	return out
}

@(private = "file")
mp4_jpeg_frames :: proc(width, height, count: int) -> (frames: [][]u8) {
	frames = make([][]u8, count)
	rgba := make([]u8, width * height * 4)
	defer delete(rgba)
	for f in 0 ..< count {
		for y in 0 ..< height {
			for x in 0 ..< width {
				i := (y * width + x) * 4
				rgba[i] = u8((x + f * 7) * 3)
				rgba[i + 1] = u8((y + f * 5) * 4)
				rgba[i + 2] = 80
				rgba[i + 3] = 255
			}
		}
		frames[f] = match.clip_jpeg_encode_rgba(raw_data(rgba), width, height, 82, context.allocator)
	}
	return
}

// Top-level MP4 boxes, in file order, as (type, size): the test of faststart and of a
// whole file. Allocated with context.temp_allocator.
@(private = "file")
mp4_boxes :: proc(data: []u8) -> (kinds: []string, offsets: []int) {
	at := 0
	kinds_dyn := make([dynamic]string, 0, 8, context.temp_allocator)
	offsets_dyn := make([dynamic]int, 0, 8, context.temp_allocator)
	for at + 8 <= len(data) {
		size := int(mp4_u32_be(data, at))
		if size < 8 || at + size > len(data) do break
		append(&kinds_dyn, string(data[at + 4:at + 8]))
		append(&offsets_dyn, at)
		at += size
	}
	return kinds_dyn[:], offsets_dyn[:]
}

@(test)
clip_mp4_encodes_avi_and_wavs_faststart :: proc(t: ^testing.T) {
	DIR :: "test_clip_mp4"
	defer os.remove_all(DIR)
	_ = os.make_directory_all(DIR)
	W, H :: 64, 48
	frames := mp4_jpeg_frames(W, H, 4)
	defer {
		for f in frames do delete(f)
		delete(frames)
	}
	avi := clipvideo.avi_encode(frames, W, H, 20, context.temp_allocator)
	testing.expect(t, len(avi) > 200, "the test AVI is written")
	testing.expect(t, os.write_entire_file(scratch_path(DIR, "in.avi"), avi) == nil, "the AVI is on disk")

	// 4 frames at 20 fps = 0.2 s: the voice is 16 kHz mono, the game 48 kHz stereo, each a
	// little longer so tail alignment takes their ends.
	voice := make([]i16, 16_000 / 5 + 400)
	for &s, i in voice do s = i16(6000 * ((i / 80) % 2 * 2 - 1))
	defer delete(voice)
	game := make([]i16, 2 * (48_000 / 5 + 2000))
	for &s, i in game do s = i16(9000 * ((i / 40) % 2 * 2 - 1))
	defer delete(game)
	voice_wav := mp4_wav(voice, 16_000, 1)
	defer delete(voice_wav)
	game_wav := mp4_wav(game, 48_000, 2)
	defer delete(game_wav)
	testing.expect(t, os.write_entire_file(scratch_path(DIR, "voice.wav"), voice_wav) == nil)
	testing.expect(t, os.write_entire_file(scratch_path(DIR, "game.wav"), game_wav) == nil)

	enc: clipvideo.Mp4_Encode
	defer clipvideo.mp4_encode_destroy(&enc)
	ok := clipvideo.mp4_encode_begin(&enc, scratch_path(DIR, "out.mp4"), scratch_path(DIR, "in.avi"),
		scratch_path(DIR, "voice.wav"), scratch_path(DIR, "game.wav"), 800)
	testing.expectf(t, ok, "the MP4 encoder starts: %s", utils.short_string_text(&enc.error))
	if !ok do return
	testing.expect_value(t, enc.frame_count, 4)
	testing.expect_value(t, enc.fps, 20)
	testing.expect_value(t, enc.width, 64)
	testing.expect_value(t, enc.height, 48)
	stage := clipvideo.Mp4_Encode_Stage.Encoding
	for stage == .Encoding do stage = clipvideo.mp4_encode_step(&enc)
	testing.expectf(t, stage == .Done, "the MP4 finishes: %s", utils.short_string_text(&enc.error))
	testing.expect_value(t, enc.frame, 4)

	data, err := os.read_entire_file(scratch_path(DIR, "out.mp4"), context.allocator)
	testing.expect(t, err == nil && len(data) > 200, "the MP4 is readable back")
	defer delete(data)
	testing.expect_value(t, string(data[4:8]), "ftyp")
	kinds, offsets := mp4_boxes(data)
	testing.expect(t, len(kinds) >= 3, "the MP4 has its top-level boxes")
	moov_at, mdat_at := -1, -1
	for kind, i in kinds {
		switch kind {
		case "moov": moov_at = offsets[i]
		case "mdat": mdat_at = offsets[i]
		}
	}
	testing.expect(t, moov_at >= 0 && mdat_at >= 0, "both the index and the media are there")
	testing.expect(t, moov_at < mdat_at, "faststart: moov comes before mdat")
	text := string(data)
	testing.expect(t, strings.contains(text, "avc1"), "an H.264 sample description is present")
	testing.expect(t, strings.contains(text, "mp4a"), "an AAC sample description is present")
	avc := strings.index(text, "avc1")
	testing.expect(t, avc > 0 && avc + 32 <= len(data), "the video sample description is readable")
	if avc > 0 && avc + 32 <= len(data) {
		testing.expect_value(t, mp4_u16_be(data, avc + 28), 64)
		testing.expect_value(t, mp4_u16_be(data, avc + 30), 48)
	}
}

@(test)
clip_mp4_pads_frames_to_macroblock_size :: proc(t: ^testing.T) {
	DIR :: "test_clip_mp4_pad"
	defer os.remove_all(DIR)
	_ = os.make_directory_all(DIR)
	// 50 high: not a multiple of 16; H.264's frame becomes 64 high, black below the image.
	W, H :: 64, 50
	frames := mp4_jpeg_frames(W, H, 2)
	defer {
		for f in frames do delete(f)
		delete(frames)
	}
	avi := clipvideo.avi_encode(frames, W, H, 15, context.temp_allocator)
	testing.expect(t, os.write_entire_file(scratch_path(DIR, "in.avi"), avi) == nil)
	enc: clipvideo.Mp4_Encode
	defer clipvideo.mp4_encode_destroy(&enc)
	ok := clipvideo.mp4_encode_begin(&enc, scratch_path(DIR, "out.mp4"), scratch_path(DIR, "in.avi"), "", "", 800)
	testing.expect(t, ok, "a clip whose height isn't a multiple of 16 still encodes")
	if !ok do return
	testing.expect_value(t, enc.width, 64)
	testing.expect_value(t, enc.height, 64)
	stage := clipvideo.Mp4_Encode_Stage.Encoding
	for stage == .Encoding do stage = clipvideo.mp4_encode_step(&enc)
	testing.expect(t, stage == .Done, "the padded MP4 finishes")
	data, err := os.read_entire_file(scratch_path(DIR, "out.mp4"), context.allocator)
	testing.expect(t, err == nil, "the padded MP4 is readable")
	defer delete(data)
	text := string(data)
	if avc := strings.index(text, "avc1"); avc > 0 && avc + 32 <= len(data) {
		testing.expect_value(t, mp4_u16_be(data, avc + 28), 64)
		testing.expect_value(t, mp4_u16_be(data, avc + 30), 64)
	}
}

@(test)
clip_mp4_refuses_missing_video :: proc(t: ^testing.T) {
	enc: clipvideo.Mp4_Encode
	defer clipvideo.mp4_encode_destroy(&enc)
	ok := clipvideo.mp4_encode_begin(&enc, "test_clip_mp4_none/out.mp4", "test_clip_mp4_none/missing.avi", "", "", 800)
	testing.expect(t, !ok, "a missing AVI doesn't start an encode")
	testing.expect_value(t, enc.stage, clipvideo.Mp4_Encode_Stage.Failed)
	testing.expect(t, len(utils.short_string_text(&enc.error)) > 0, "and says why")
}

@(private = "file")
scratch_path :: proc(dir, name: string) -> string {
	return strings.concatenate({dir, "/", name}, context.temp_allocator)
}

