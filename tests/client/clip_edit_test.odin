package client_test

// The Clips editor's pure parts: cutting a clip's AVI frames and its voice/game WAVs to
// multiple selected ranges (joined in order), tail alignment, normalization of ranges,
// and the edited upload's duration.

import "core:testing"

import clipvideo "../../apps/client/clipvideo"
import "../../apps/client/match"
import "../../apps/client/menu"

@(private = "file")
ce_u16 :: proc(data: []u8, at: int) -> u16 {
	return u16(data[at]) | u16(data[at + 1]) << 8
}

@(private = "file")
ce_u32 :: proc(data: []u8, at: int) -> u32 {
	return u32(data[at]) | u32(data[at + 1]) << 8 | u32(data[at + 2]) << 16 | u32(data[at + 3]) << 24
}

@(private = "file")
ce_put_u16 :: proc(out: []u8, at: int, v: u16) {
	out[at], out[at + 1] = u8(v), u8(v >> 8)
}

@(private = "file")
ce_put_u32 :: proc(out: []u8, at: int, v: u32) {
	for i in 0 ..< 4 do out[at + i] = u8(v >> (8 * u32(i)))
}

// A canonical PCM WAV of 16-bit samples at `rate`, 1 or 2 channels; interleaved when
// stereo. The caller owns it.
@(private = "file")
ce_wav :: proc(samples: []i16, rate, channels: int) -> []u8 {
	data_size := len(samples) * 2
	out := make([]u8, 44 + data_size)
	copy(out[0:], "RIFF")
	ce_put_u32(out, 4, u32(36 + data_size))
	copy(out[8:], "WAVE")
	copy(out[12:], "fmt ")
	ce_put_u32(out, 16, 16)
	ce_put_u16(out, 20, 1)
	ce_put_u16(out, 22, u16(channels))
	ce_put_u32(out, 24, u32(rate))
	ce_put_u32(out, 28, u32(rate * channels * 2))
	ce_put_u16(out, 32, u16(channels * 2))
	ce_put_u16(out, 34, 16)
	copy(out[36:], "data")
	ce_put_u32(out, 40, u32(data_size))
	for v, i in samples do ce_put_u16(out, 44 + 2 * i, u16(v))
	return out
}

@(private = "file")
ce_samples :: proc(wav: []u8, channels := 1) -> []i16 {
	if len(wav) < 44 do return nil
	n := int(ce_u32(wav, 40)) / 2
	out := make([]i16, n)
	for i in 0 ..< n do out[i] = i16(ce_u16(wav, 44 + 2 * i))
	_ = channels
	return out
}

@(test)
clipvideo_normalize_ranges_clamps_sorts_and_merges :: proc(t: ^testing.T) {
	got := clipvideo.normalize_ranges([]clipvideo.Frame_Range{
		{70, 90}, {10, 30}, {20, 40}, {-5, 5}, {95, 120}, {50, 50},
	}, 100, context.allocator)
	defer delete(got, context.allocator)
	testing.expect_value(t, len(got), 4)
	want := []clipvideo.Frame_Range{{0, 5}, {10, 40}, {70, 90}, {95, 100}}
	for r, i in want {
		testing.expect_value(t, got[i].start, r.start)
		testing.expect_value(t, got[i].end, r.end)
	}
	// touching ranges merge too
	merged := clipvideo.normalize_ranges([]clipvideo.Frame_Range{{5, 10}, {0, 5}}, 20, context.allocator)
	defer delete(merged, context.allocator)
	testing.expect_value(t, len(merged), 1)
	testing.expect_value(t, merged[0].start, 0)
	testing.expect_value(t, merged[0].end, 10)
	testing.expect(t, clipvideo.normalize_ranges(nil, 10) == nil, "no ranges selected")
}

@(test)
clipvideo_wav_cut_segments_joins_aligns_and_pads :: proc(t: ^testing.T) {
	// Mono at 10 Hz, 20 frames (2 s): values 0..19. Keep 0.2..0.5 and 1.1..1.4 => frames
	// 2,3,4 and 11,12,13.
	src := make([]i16, 20)
	for i in 0 ..< 20 do src[i] = i16(i)
	wav := ce_wav(src, 10, 1)
	defer delete(wav)
	spans := []clipvideo.Time_Span{{0.2, 0.5}, {1.1, 1.4}}
	out, ok := clipvideo.wav_cut_segments(wav, spans, 2.0, context.allocator)
	defer delete(out, context.allocator)
	testing.expect(t, ok, "the WAV cuts")
	testing.expect_value(t, string(out[0:4]), "RIFF")
	testing.expect_value(t, string(out[8:12]), "WAVE")
	testing.expect_value(t, ce_u16(out, 22), u16(1)) // mono kept
	testing.expect_value(t, ce_u32(out, 24), u32(10)) // rate kept
	testing.expect_value(t, ce_u16(out, 34), u16(16))
	testing.expect_value(t, ce_u32(out, 40), u32(6 * 2))
	got := ce_samples(out)
	defer delete(got)
	want := []i16{2, 3, 4, 11, 12, 13}
	testing.expect_value(t, len(got), len(want))
	for v, i in want do testing.expect_value(t, got[i], v)

	// A soundtrack longer than the video is tail-aligned: 3 s of audio under a 2 s video
	// drops its first second before the spans are taken.
	long := make([]i16, 30)
	for i in 0 ..< 30 do long[i] = i16(i)
	long_wav := ce_wav(long, 10, 1)
	defer delete(long_wav)
	tail, tok := clipvideo.wav_cut_segments(long_wav, []clipvideo.Time_Span{{0.0, 0.5}}, 2.0, context.allocator)
	defer delete(tail, context.allocator)
	testing.expect(t, tok)
	tgot := ce_samples(tail)
	defer delete(tgot)
	twant := []i16{10, 11, 12, 13, 14}
	testing.expect_value(t, len(tgot), len(twant))
	for v, i in twant do testing.expect_value(t, tgot[i], v)

	// A track shorter than the video is silent past its end; the cut length still
	// follows the selected span.
	short_wav := ce_wav([]i16{7, 8, 9, 10}, 10, 1) // 0.4 s
	defer delete(short_wav)
	short_out, sok := clipvideo.wav_cut_segments(short_wav, []clipvideo.Time_Span{{0.2, 0.3}, {1.0, 1.2}}, 2.0, context.allocator)
	defer delete(short_out, context.allocator)
	testing.expect(t, sok)
	sgot := ce_samples(short_out)
	defer delete(sgot)
	swant := []i16{9, 0, 0}
	testing.expect_value(t, len(sgot), len(swant))
	for v, i in swant do testing.expect_value(t, sgot[i], v)

	// Stereo keeps both channels (interleaved).
	stereo := ce_wav([]i16{10, 20, 30, 40, 50, 60, 70, 80}, 10, 2) // 4 frames
	defer delete(stereo)
	st_out, stok := clipvideo.wav_cut_segments(stereo, []clipvideo.Time_Span{{0.1, 0.3}}, 0.4, context.allocator)
	defer delete(st_out, context.allocator)
	testing.expect(t, stok)
	testing.expect_value(t, ce_u16(st_out, 22), u16(2))
	stgot := ce_samples(st_out)
	defer delete(stgot)
	swant2 := []i16{30, 40, 50, 60}
	testing.expect_value(t, len(stgot), len(swant2))
	for v, i in swant2 do testing.expect_value(t, stgot[i], v)

	// Bad input or no selection: nothing comes out.
	_, bad := clipvideo.wav_cut_segments([]u8{1, 2, 3}, spans, 2.0, context.allocator)
	testing.expect(t, !bad, "a non-WAV is refused")
	_, empty := clipvideo.wav_cut_segments(wav, []clipvideo.Time_Span{{0.5, 0.5}}, 2.0, context.allocator)
	testing.expect(t, !empty, "an empty selection is refused")
}

@(test)
clipvideo_edit_clip_media_joins_frames_and_sound :: proc(t: ^testing.T) {
	// Six fake MJPEG frames and mono/stereo WAVs at 30 Hz, one sample a frame.
	frames := [][]u8{
		{0xFF, 0xD8, 0x01}, {0xFF, 0xD8, 0x02}, {0xFF, 0xD8, 0x03},
		{0xFF, 0xD8, 0x04}, {0xFF, 0xD8, 0x05}, {0xFF, 0xD8, 0x06},
	}
	avi := match.clip_avi_encode(frames, 64, 48, 30, context.allocator)
	defer delete(avi)
	voice_src := []i16{0, 1, 2, 3, 4, 5}
	game_src := []i16{10, 20, 30, 40, 50, 60, 70, 80, 130, 140, 150, 160}
	voice := ce_wav(voice_src, 30, 1)
	defer delete(voice)
	game := ce_wav(game_src, 30, 2)
	defer delete(game)

	// Keep frames 1..3 and 4..6; the gap (frame 3 is the end of 1..3, so 3 and 4 touch):
	// normalized is 1..6; then keep 0..1 and 4..6 to exercise an actual gap.
	result, ok := clipvideo.edit_clip_media(avi, voice, game, []clipvideo.Frame_Range{{4, 6}, {0, 1}}, context.allocator)
	testing.expect(t, ok, "the clip edits")
	defer {
		delete(result.avi, context.allocator)
		if result.voice != nil do delete(result.voice, context.allocator)
		if result.game != nil do delete(result.game, context.allocator)
	}
	testing.expect_value(t, result.frames, 3) // frame 0, frame 4, frame 5
	testing.expect(t, result.duration > 0.099 && result.duration < 0.101, "3 frames at 30 fps is 0.1 s")

	info, parsed := clipvideo.parse_avi(result.avi)
	defer clipvideo.avi_info_destroy(&info)
	testing.expect(t, parsed, "the cut AVI parses")
	testing.expect_value(t, info.width, 64)
	testing.expect_value(t, info.height, 48)
	testing.expect_value(t, info.frame_count, 3)
	testing.expect_value(t, info.rate, 30)
	testing.expect_value(t, info.scale, 1)
	testing.expect_value(t, info.frames[0][2], u8(1)) // frame 0
	testing.expect_value(t, info.frames[1][2], u8(5)) // frame 4
	testing.expect_value(t, info.frames[2][2], u8(6)) // frame 5

	vout, _, vok := clipvideo.wav_decode(result.voice, context.allocator)
	defer delete(vout)
	testing.expect(t, vok)
	testing.expect_value(t, len(vout), 3)
	testing.expect_value(t, vout[0], i16(0))
	testing.expect_value(t, vout[1], i16(4))
	testing.expect_value(t, vout[2], i16(5))

	gout := ce_samples(result.game)
	defer delete(gout)
	// stereo frames 0, 4, 5: (10,20), (130,140), (150,160)
	want_game := []i16{10, 20, 130, 140, 150, 160}
	testing.expect_value(t, len(gout), len(want_game))
	for v, i in want_game do testing.expect_value(t, gout[i], v)
}

@(test)
clipvideo_edit_clip_media_aligns_long_soundtracks :: proc(t: ^testing.T) {
	frames := [][]u8{{0xFF, 0xD8, 1}, {0xFF, 0xD8, 2}, {0xFF, 0xD8, 3}, {0xFF, 0xD8, 4}, {0xFF, 0xD8, 5}, {0xFF, 0xD8, 6}}
	avi := match.clip_avi_encode(frames, 32, 24, 30, context.allocator)
	defer delete(avi)
	// A 0.3 s voice track under a 0.2 s video: the last 0.2 s line up with it.
	voice := ce_wav([]i16{0, 1, 2, 3, 4, 5, 6, 7, 8}, 30, 1)
	defer delete(voice)
	result, ok := clipvideo.edit_clip_media(avi, voice, nil, []clipvideo.Frame_Range{{0, 2}}, context.allocator)
	testing.expect(t, ok, "the clip edits")
	defer {
		delete(result.avi, context.allocator)
		if result.voice != nil do delete(result.voice, context.allocator)
	}
	testing.expect(t, result.game == nil, "no game audio in, none out")
	vout, _, vok := clipvideo.wav_decode(result.voice, context.allocator)
	defer delete(vout)
	testing.expect(t, vok)
	testing.expect_value(t, len(vout), 2)
	testing.expect_value(t, vout[0], i16(3))
	testing.expect_value(t, vout[1], i16(4))
}

@(test)
clips_edited_video_seconds :: proc(t: ^testing.T) {
	// 305 frames at 30 fps = 10.17 s -> 10; at least 1 for a very short cut.
	testing.expect_value(t, menu.clips_video_seconds(305, 30, 1), i32(10))
	testing.expect_value(t, menu.clips_video_seconds(450, 30, 1), i32(15))
	testing.expect_value(t, menu.clips_video_seconds(1, 30, 1), i32(1))
	testing.expect_value(t, menu.clips_video_seconds(0, 30, 1), i32(0))
	testing.expect_value(t, menu.clips_video_seconds(300, 0, 1), i32(0))
}

@(test)
clipvideo_edit_clip_media_refuses_empty_or_bad_input :: proc(t: ^testing.T) {
	frames := [][]u8{{0xFF, 0xD8, 1}, {0xFF, 0xD8, 2}}
	avi := match.clip_avi_encode(frames, 32, 24, 30, context.allocator)
	defer delete(avi)

	_, none := clipvideo.edit_clip_media(avi, nil, nil, nil, context.allocator)
	testing.expect(t, !none, "no selected ranges is refused")
	_, bad := clipvideo.edit_clip_media(avi, []u8{1, 2, 3}, nil, []clipvideo.Frame_Range{{0, 1}}, context.allocator)
	testing.expect(t, !bad, "a bad voice track is refused")
	_, bad_game := clipvideo.edit_clip_media(avi, nil, []u8{1, 2, 3}, []clipvideo.Frame_Range{{0, 1}}, context.allocator)
	testing.expect(t, !bad_game, "a bad game track is refused")

	// Silent clip: no WAVs in, none out, still a valid cut.
	res, ok := clipvideo.edit_clip_media(avi, nil, nil, []clipvideo.Frame_Range{{0, 2}}, context.allocator)
	testing.expect(t, ok, "a clip without audio edits")
	defer delete(res.avi, context.allocator)
	testing.expect(t, res.voice == nil && res.game == nil, "no audio in, no audio out")
}
