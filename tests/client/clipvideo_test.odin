package client_test

// The clip video player's pure parts (apps/client/clipvideo): the MJPEG AVI parser
// against AVIs made with match.clip_avi_encode, the PCM WAV reader, the voice + game
// audio mixer (levels, linear resampling, clipping, length) and the tail alignment of
// long soundtracks under a clip's last seconds of video. No window, texture, audio
// device or player is opened here.

import "core:math"
import "core:os"
import "core:testing"

import stb "vendor:stb/image"

import clipvideo "../../apps/client/clipvideo"
import "../../apps/client/match"

@(private = "file")
cv_u32 :: proc(data: []u8, at: int) -> u32 {
	return u32(data[at]) | u32(data[at + 1]) << 8 | u32(data[at + 2]) << 16 | u32(data[at + 3]) << 24
}

@(private = "file")
cv_put_u16 :: proc(out: []u8, at: int, v: u16) {
	out[at], out[at + 1] = u8(v), u8(v >> 8)
}

@(private = "file")
cv_put_u32 :: proc(out: []u8, at: int, v: u32) {
	for i in 0 ..< 4 do out[at + i] = u8(v >> (8 * u32(i)))
}

// A canonical 44-byte-header PCM WAV of 16-bit samples at `rate`, 1 or 2 channels. The
// caller owns it.
@(private = "file")
cv_wav :: proc(samples: []i16, rate, channels: int) -> []u8 {
	data_size := len(samples) * 2
	out := make([]u8, 44 + data_size)
	copy(out[0:], "RIFF")
	cv_put_u32(out, 4, u32(36 + data_size))
	copy(out[8:], "WAVE")
	copy(out[12:], "fmt ")
	cv_put_u32(out, 16, 16)
	cv_put_u16(out, 20, 1) // PCM
	cv_put_u16(out, 22, u16(channels))
	cv_put_u32(out, 24, u32(rate))
	cv_put_u32(out, 28, u32(rate * channels * 2))
	cv_put_u16(out, 32, u16(channels * 2))
	cv_put_u16(out, 34, 16)
	copy(out[36:], "data")
	cv_put_u32(out, 40, u32(data_size))
	for v, i in samples do cv_put_u16(out, 44 + 2 * i, u16(v))
	return out
}

// `avi` with a chunk (`id` and `body`, padded to an even length) appended at the end of
// its movi list, the RIFF size and the LIST movi size updated. clip_avi_encode's movi
// is its last list: "LIST" at 212, its size at 216, "movi" at 220, chunks from 224.
// The returned bytes are a new allocation; the caller owns them.
@(private = "file")
cv_avi_append_chunk :: proc(avi: []u8, id: string, body: []u8) -> []u8 {
	extra := 8 + len(body) + (len(body) & 1)
	out := make([]u8, len(avi) + extra)
	copy(out, avi)
	at := len(avi)
	copy(out[at:], id)
	cv_put_u32(out, at + 4, u32(len(body)))
	copy(out[at + 8:], body)
	// the padding byte is already zero
	cv_put_u32(out, 4, u32(len(out) - 8))
	cv_put_u32(out, 216, cv_u32(out, 216) + u32(extra))
	return out
}

@(test)
clipvideo_parse_avi_reads_frames_fps_and_duration :: proc(t: ^testing.T) {
	W, H :: 64, 48
	rgba := make([]u8, W * H * 4, context.allocator)
	defer delete(rgba)
	for y in 0 ..< H {
		for x in 0 ..< W {
			i := (y * W + x) * 4
			rgba[i] = u8(x * 4)
			rgba[i + 1] = u8(y * 5)
			rgba[i + 2] = 90
			rgba[i + 3] = 255
		}
	}
	real_jpeg := match.clip_jpeg_encode_rgba(raw_data(rgba), W, H, 80, context.allocator)
	defer delete(real_jpeg)
	// an odd-length frame (a pad byte follows it in movi) and an even-length one
	f0 := []u8{0xFF, 0xD8, 0x01}
	f1 := []u8{0xFF, 0xD8, 0x02, 0x03}
	frames := [][]u8{f0, f1, real_jpeg}
	avi := match.clip_avi_encode(frames, W, H, 30, context.allocator)
	defer delete(avi)

	info, ok := clipvideo.parse_avi(avi)
	defer clipvideo.avi_info_destroy(&info)
	testing.expect(t, ok, "the AVI parses")
	testing.expect_value(t, info.width, W)
	testing.expect_value(t, info.height, H)
	testing.expect_value(t, info.frame_count, 3)
	testing.expect_value(t, len(info.frames), 3)
	testing.expect_value(t, info.fps, f64(30))
	testing.expect_value(t, info.rate, 30)
	testing.expect_value(t, info.scale, 1)
	testing.expect(t, math.abs(info.duration - 0.1) < 1e-9, "3 frames at 30 fps are 0.1 s")

	// each frame is its chunk's JPEG bytes, in order, and the odd chunk's pad byte isn't one
	for frame, i in frames {
		testing.expect_value(t, len(info.frames[i]), len(frame))
		for b, j in frame do testing.expect_value(t, info.frames[i][j], b)
	}
	// zero copy: the frame slices point into the AVI bytes, after each 8-byte chunk header
	testing.expect(t, &info.frames[0][0] == &avi[232], "frame 0 starts after its `00dc` header")
	testing.expect(t, &info.frames[1][0] == &avi[244], "frame 1 follows the pad byte of frame 0")
	testing.expect(t, &info.frames[2][0] == &avi[256], "frame 2 follows frame 1's even chunk")
	testing.expect(t, len(info.frames[2]) == len(real_jpeg), "frame 2 is the real JPEG's bytes")
}

@(test)
clipvideo_parse_avi_rate_over_scale_and_soundtrack_length :: proc(t: ^testing.T) {
	W, H :: 32, 18
	frames := [][]u8{{0xFF, 0xD8, 1}, {0xFF, 0xD8, 2}, {0xFF, 0xD8, 3, 4}}
	avi := match.clip_avi_encode(frames, W, H, 30, context.allocator)
	defer delete(avi)

	// a producer that writes 3000/100 instead of 30/1: the same 30 fps
	scaled := make([]u8, len(avi), context.allocator)
	defer delete(scaled)
	copy(scaled, avi)
	cv_put_u32(scaled, 128, 100) // strh dwScale
	cv_put_u32(scaled, 132, 3000) // strh dwRate
	info, ok := clipvideo.parse_avi(scaled)
	defer clipvideo.avi_info_destroy(&info)
	testing.expect(t, ok, "the rate and scale are read")
	testing.expect_value(t, info.rate, 3000)
	testing.expect_value(t, info.scale, 100)
	testing.expect_value(t, info.fps, f64(30))
	testing.expect(t, math.abs(info.duration - 0.1) < 1e-9, "3 frames at 30 fps are 0.1 s")

	// 15 fps: 3 frames are 0.2 s
	avi15 := match.clip_avi_encode(frames, W, H, 15, context.allocator)
	defer delete(avi15)
	info15, ok15 := clipvideo.parse_avi(avi15)
	defer clipvideo.avi_info_destroy(&info15)
	testing.expect(t, ok15)
	testing.expect_value(t, info15.fps, f64(15))
	testing.expect(t, math.abs(info15.duration - 0.2) < 1e-9)

	// the soundtrack is the video's length in 48 kHz frames
	testing.expect_value(t, clipvideo.audio_frame_count(info.duration), 4800) // 0.1 s
	testing.expect_value(t, clipvideo.audio_frame_count(0.2), 9600) // 15 fps, 3 frames
	testing.expect_value(t, clipvideo.audio_frame_count(30.0), 30 * 48000)
	testing.expect_value(t, clipvideo.audio_frame_count(0), 0)
	testing.expect_value(t, clipvideo.audio_frame_count(-1.0), 0)
}

@(test)
clipvideo_parse_avi_tolerates_other_producers :: proc(t: ^testing.T) {
	W, H :: 32, 18
	frames := [][]u8{{0xFF, 0xD8, 1}, {0xFF, 0xD8, 2, 3}, {0xFF, 0xD8, 4, 5, 6}}
	avi := match.clip_avi_encode(frames, W, H, 30, context.allocator)
	defer delete(avi)

	// the header's frame count is not trusted: the movi chunks are the frames
	header_count := make([]u8, len(avi), context.allocator)
	defer delete(header_count)
	copy(header_count, avi)
	cv_put_u32(header_count, 48, 999) // avih dwTotalFrames
	hc, hc_ok := clipvideo.parse_avi(header_count)
	defer clipvideo.avi_info_destroy(&hc)
	testing.expect(t, hc_ok)
	testing.expect_value(t, hc.frame_count, 3)

	// a top-down BITMAPINFOHEADER (negative biHeight) is still the frame's height
	top_down := make([]u8, len(avi), context.allocator)
	defer delete(top_down)
	copy(top_down, avi)
	cv_put_u32(top_down, 180, (~u32(H)) + 1) // strf biHeight, two's complement of H
	td, td_ok := clipvideo.parse_avi(top_down)
	defer clipvideo.avi_info_destroy(&td)
	testing.expect(t, td_ok)
	testing.expect_value(t, td.width, W)
	testing.expect_value(t, td.height, H)

	// without strf's or rcFrame's dimensions, avih's are used
	avih_dims := make([]u8, len(avi), context.allocator)
	defer delete(avih_dims)
	copy(avih_dims, avi)
	cv_put_u32(avih_dims, 176, 0) // strf biWidth
	cv_put_u32(avih_dims, 180, 0) // strf biHeight
	cv_put_u16(avih_dims, 160, 0) // strh rcFrame.right
	cv_put_u16(avih_dims, 162, 0) // strh rcFrame.bottom
	ad, ad_ok := clipvideo.parse_avi(avih_dims)
	defer clipvideo.avi_info_destroy(&ad)
	testing.expect(t, ad_ok, "the fallback size is read")
	testing.expect_value(t, ad.width, W)
	testing.expect_value(t, ad.height, H)

	// a non-video chunk in movi (an audio chunk, 00wb) is skipped...
	with_audio := cv_avi_append_chunk(avi, "00wb", []u8{1, 2, 3, 4})
	defer delete(with_audio)
	wa, wa_ok := clipvideo.parse_avi(with_audio)
	defer clipvideo.avi_info_destroy(&wa)
	testing.expect(t, wa_ok)
	testing.expect_value(t, wa.frame_count, 3)
	for frame, i in frames {
		testing.expect_value(t, len(wa.frames[i]), len(frame))
		for b, j in frame do testing.expect_value(t, wa.frames[i][j], b)
	}

	// ... and a video chunk of another stream number (01dc) is another frame
	with_other := cv_avi_append_chunk(with_audio, "01dc", []u8{0xFF, 0xD8, 0x77})
	defer delete(with_other)
	wo, wo_ok := clipvideo.parse_avi(with_other)
	defer clipvideo.avi_info_destroy(&wo)
	testing.expect(t, wo_ok)
	testing.expect_value(t, wo.frame_count, 4)
	testing.expect_value(t, wo.frames[3][0], u8(0xFF))
	testing.expect_value(t, wo.frames[3][2], u8(0x77))
}

@(test)
clipvideo_parse_avi_refuses_what_is_not_a_playable_avi :: proc(t: ^testing.T) {
	no, no_ok := clipvideo.parse_avi(nil)
	testing.expect(t, !no_ok && no.frame_count == 0 && len(no.frames) == 0 && no.width == 0)
	_, short_ok := clipvideo.parse_avi([]u8{1, 2, 3, 4})
	testing.expect(t, !short_ok)
	_, garbage_ok := clipvideo.parse_avi([]u8{0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0})
	testing.expect(t, !garbage_ok)

	W, H :: 32, 18
	frames := [][]u8{{0xFF, 0xD8, 1}, {0xFF, 0xD8, 2}}
	avi := match.clip_avi_encode(frames, W, H, 30, context.allocator)
	defer delete(avi)

	// cut before the movi: the header is there, the frames are not
	head, head_ok := clipvideo.parse_avi(avi[:224])
	testing.expect(t, !head_ok && len(head.frames) == 0)

	// no movi list at all
	no_movi := make([]u8, len(avi), context.allocator)
	defer delete(no_movi)
	copy(no_movi, avi)
	copy(no_movi[220:224], "moov")
	_, nm_ok := clipvideo.parse_avi(no_movi)
	testing.expect(t, !nm_ok)

	// a movi with only an audio chunk: no video frames
	audio_only := cv_avi_append_chunk(avi[:224], "00wb", []u8{1, 2, 3, 4})
	defer delete(audio_only)
	_, ao_ok := clipvideo.parse_avi(audio_only)
	testing.expect(t, !ao_ok)

	// no rate in the stream header nor microseconds in avih: no duration to play
	no_rate := make([]u8, len(avi), context.allocator)
	defer delete(no_rate)
	copy(no_rate, avi)
	cv_put_u32(no_rate, 32, 0) // avih dwMicroSecPerFrame
	cv_put_u32(no_rate, 132, 0) // strh dwRate
	_, nr_ok := clipvideo.parse_avi(no_rate)
	testing.expect(t, !nr_ok)

	// no dimensions anywhere
	no_dims := make([]u8, len(avi), context.allocator)
	defer delete(no_dims)
	copy(no_dims, avi)
	cv_put_u32(no_dims, 176, 0) // strf biWidth
	cv_put_u32(no_dims, 180, 0) // strf biHeight
	cv_put_u16(no_dims, 160, 0) // strh rcFrame.right
	cv_put_u16(no_dims, 162, 0) // strh rcFrame.bottom
	cv_put_u32(no_dims, 64, 0) // avih dwWidth
	cv_put_u32(no_dims, 68, 0) // avih dwHeight
	_, nd_ok := clipvideo.parse_avi(no_dims)
	testing.expect(t, !nd_ok)
}

@(test)
clipvideo_avi_and_wav_files_roundtrip :: proc(t: ^testing.T) {
	DIR :: "test_clipvideo"
	AVI_PATH :: "test_clipvideo/clip.avi"
	WAV_PATH :: "test_clipvideo/voice.wav"
	defer os.remove_all(DIR)
	_ = os.make_directory_all(DIR)

	// the game's own clip files, written and read back as player_open reads them
	W, H :: 64, 48
	rgba := make([]u8, W * H * 4, context.allocator)
	defer delete(rgba)
	for y in 0 ..< H {
		for x in 0 ..< W {
			i := (y * W + x) * 4
			rgba[i] = u8(x * 4)
			rgba[i + 1] = u8(y * 5)
			rgba[i + 2] = 120
			rgba[i + 3] = 255
		}
	}
	jpeg0 := match.clip_jpeg_encode_rgba(raw_data(rgba), W, H, 80, context.allocator)
	defer delete(jpeg0)
	jpeg1 := match.clip_jpeg_encode_rgba(raw_data(rgba), W, H, 60, context.allocator)
	defer delete(jpeg1)
	frames := [][]u8{jpeg0, jpeg1}
	avi := match.clip_avi_encode(frames, W, H, 30, context.allocator)
	defer delete(avi)
	testing.expect(t, os.write_entire_file(AVI_PATH, avi) == nil, "the AVI is written")
	voice := []i16{300, 0}
	wav := match.clip_wav_encode(voice, context.allocator)
	defer delete(wav)
	testing.expect(t, os.write_entire_file(WAV_PATH, wav) == nil, "the voice WAV is written")

	avi_data, avi_err := os.read_entire_file(AVI_PATH, context.allocator)
	testing.expect(t, avi_err == nil, "the AVI is read back")
	defer delete(avi_data)
	info, ok := clipvideo.parse_avi(avi_data)
	defer clipvideo.avi_info_destroy(&info)
	testing.expect(t, ok, "the file's AVI parses")
	testing.expect_value(t, info.frame_count, 2)
	testing.expect_value(t, info.width, W)
	testing.expect_value(t, info.height, H)
	testing.expect_value(t, info.fps, f64(30))
	testing.expect(t, math.abs(info.duration - 2.0 / 30.0) < 1e-9)
	for frame, i in frames {
		testing.expect_value(t, len(info.frames[i]), len(frame))
		for b, j in frame do testing.expect_value(t, info.frames[i][j], b)
	}

	wav_data, wav_err := os.read_entire_file(WAV_PATH, context.allocator)
	testing.expect(t, wav_err == nil, "the WAV is read back")
	defer delete(wav_data)
	samples, rate, decoded := clipvideo.wav_decode(wav_data)
	defer delete(samples)
	testing.expect(t, decoded, "the voice WAV decodes")
	testing.expect_value(t, rate, 16000)
	testing.expect_value(t, len(samples), 2)
	testing.expect_value(t, samples[0], i16(300))
	testing.expect_value(t, samples[1], i16(0))

	// the mixed track is exactly the video's length: 2 frames at 30 fps is 3200 samples
	mixed := clipvideo.mix_audio(samples, nil, rate, 0, clipvideo.CLIPVIDEO_RATE, clipvideo.audio_frame_count(info.duration))
	defer delete(mixed)
	testing.expect_value(t, len(mixed), 3200)
	testing.expect_value(t, mixed[0], i16(300))
	testing.expect_value(t, mixed[1], i16(200))
	testing.expect_value(t, mixed[2], i16(100))
	testing.expect_value(t, mixed[3], i16(0))
	testing.expect_value(t, mixed[4], i16(0))
	testing.expect_value(t, mixed[len(mixed) - 1], i16(0))
}

@(test)
clipvideo_wav_decodes_pcm_mono_and_stereo :: proc(t: ^testing.T) {
	// the clip's voice WAV, 16 kHz mono, through match.clip_wav_encode
	voice := []i16{0, 1, -1, 32767, -32768, 1234, -5678}
	vwav := match.clip_wav_encode(voice, context.allocator)
	defer delete(vwav)
	back, rate, ok := clipvideo.wav_decode(vwav)
	defer delete(back)
	testing.expect(t, ok, "the voice WAV decodes")
	testing.expect_value(t, rate, 16000)
	testing.expect_value(t, len(back), len(voice))
	for sample, i in voice do testing.expect_value(t, back[i], sample)

	// 48 kHz stereo game audio: the two channels are averaged
	stereo := []i16{1000, 3000, -1000, -3000, 100, 200, 32767, 32767}
	gwav := cv_wav(stereo, 48000, 2)
	defer delete(gwav)
	gs, grate, gok := clipvideo.wav_decode(gwav)
	defer delete(gs)
	testing.expect(t, gok, "the stereo WAV decodes")
	testing.expect_value(t, grate, 48000)
	testing.expect_value(t, len(gs), 4)
	testing.expect_value(t, gs[0], i16(2000))
	testing.expect_value(t, gs[1], i16(-2000))
	testing.expect_value(t, gs[2], i16(150))
	testing.expect_value(t, gs[3], i16(32767))

	// any rate: 8 kHz mono
	mwav := cv_wav([]i16{7, -7, 700}, 8000, 1)
	defer delete(mwav)
	ms, mrate, mok := clipvideo.wav_decode(mwav)
	defer delete(ms)
	testing.expect(t, mok)
	testing.expect_value(t, mrate, 8000)
	testing.expect_value(t, len(ms), 3)
	testing.expect_value(t, ms[2], i16(700))

	// not a WAV, empty, and a WAV that isn't 16-bit PCM or isn't PCM are refused
	_, _, nope_ok := clipvideo.wav_decode([]u8{1, 2, 3})
	testing.expect(t, !nope_ok)
	_, _, empty_ok := clipvideo.wav_decode(nil)
	testing.expect(t, !empty_ok)
	eight_bit := cv_wav([]i16{1, 2}, 8000, 1)
	defer delete(eight_bit)
	cv_put_u16(eight_bit, 34, 8) // bits per sample
	bs, _, b_ok := clipvideo.wav_decode(eight_bit)
	testing.expect(t, !b_ok && len(bs) == 0)
	float := cv_wav([]i16{1, 2}, 8000, 1)
	defer delete(float)
	cv_put_u16(float, 20, 3) // IEEE float format
	fs, _, f_ok := clipvideo.wav_decode(float)
	testing.expect(t, !f_ok && len(fs) == 0)
}

@(test)
clipvideo_mix_audio_levels_gain_and_clipping :: proc(t: ^testing.T) {
	// a constant voice at 16 kHz and a constant game track at 48 kHz, over 3 frames
	voice := []i16{1000, 1000}
	game := []i16{1500, 1500, 1500}
	out := clipvideo.mix_audio(voice, game, 16000, 48000, 48000, 3)
	defer delete(out)
	testing.expect_value(t, len(out), 3)
	// voice at 1.0 (1000) plus game at 0.9 (1500 * 0.9 = 1350)
	for v in out do testing.expect_value(t, v, i16(2350))

	// one track alone: voice at full level, the game at 0.9
	vonly := clipvideo.mix_audio(voice, nil, 16000, 0, 48000, 3)
	defer delete(vonly)
	for v in vonly do testing.expect_value(t, v, i16(1000))
	gonly := clipvideo.mix_audio(nil, game, 0, 48000, 48000, 3)
	defer delete(gonly)
	for v in gonly do testing.expect_value(t, v, i16(1350))

	// the sum is clamped, not wrapped, at both ends
	loud_v := []i16{32767, 32767}
	loud_g := []i16{32767, 32767}
	loud := clipvideo.mix_audio(loud_v, loud_g, 48000, 48000, 48000, 2)
	defer delete(loud)
	for v in loud do testing.expect_value(t, v, i16(32767))
	quiet_v := []i16{-32768, -32768}
	quiet_g := []i16{-32768, -32768}
	quiet := clipvideo.mix_audio(quiet_v, quiet_g, 48000, 48000, 48000, 2)
	defer delete(quiet)
	for v in quiet do testing.expect_value(t, v, i16(-32768))

	// no tracks: silence for as long as asked; no frames: nothing
	silent := clipvideo.mix_audio(nil, nil, 0, 0, 48000, 4)
	defer delete(silent)
	testing.expect_value(t, len(silent), 4)
	for v in silent do testing.expect_value(t, v, i16(0))
	empty := clipvideo.mix_audio(voice, game, 16000, 48000, 48000, 0)
	defer delete(empty)
	testing.expect_value(t, len(empty), 0)
}

@(test)
clipvideo_mix_audio_resamples_linearly :: proc(t: ^testing.T) {
	// 16 kHz -> 48 kHz: each input interval is three output frames, interpolated
	voice := []i16{1000, 2000, 0}
	out := clipvideo.mix_audio(voice, nil, 16000, 0, 48000, 8)
	defer delete(out)
	// 1000, 1000+1000/3, 1000+2000/3, 2000, 2000-2000/3, 2000-4000/3, 0, 0
	want := [?]i16{1000, 1333, 1667, 2000, 1333, 667, 0, 0}
	testing.expect_value(t, len(out), len(want))
	for w, i in want do testing.expect_value(t, out[i], w)

	// 24 kHz -> 48 kHz at 0.9: the halfway output frame is the average of its neighbours
	game := []i16{400, 800}
	g := clipvideo.mix_audio(nil, game, 0, 24000, 48000, 4)
	defer delete(g)
	gwant := [?]i16{360, 540, 720, 360}
	testing.expect_value(t, len(g), len(gwant))
	for w, i in gwant do testing.expect_value(t, g[i], w)

	// the real clip tracks: a 16 kHz voice WAV and a 48 kHz stereo game WAV, decoded and
	// mixed the way player_open mixes them
	voice_wav := match.clip_wav_encode([]i16{300, 0}, context.allocator)
	defer delete(voice_wav)
	vs, vr, vok := clipvideo.wav_decode(voice_wav)
	defer delete(vs)
	testing.expect(t, vok)
	stereo := []i16{2000, 1000, 2000, 1000, 2000, 1000, 2000, 1000, 2000, 1000, 2000, 1000}
	game_wav := cv_wav(stereo, 48000, 2)
	defer delete(game_wav)
	gs, gr, gok := clipvideo.wav_decode(game_wav)
	defer delete(gs)
	testing.expect(t, gok)
	mixed := clipvideo.mix_audio(vs, gs, vr, gr, clipvideo.CLIPVIDEO_RATE, 6)
	defer delete(mixed)
	// voice 300, 200, 100, 0 ...; game downmixed to 1500 at 0.9 = 1350
	mwant := [?]i16{1650, 1550, 1450, 1350, 1350, 1350}
	testing.expect_value(t, len(mixed), len(mwant))
	for w, i in mwant do testing.expect_value(t, mixed[i], w)
}

@(test)
clipvideo_tail_aligns_longer_audio_to_the_video :: proc(t: ^testing.T) {
	// a 60 s clip's AVI is only its last 30 s, while the WAVs cover all 60 s: a track
	// longer than the video starts that much into itself, so both end together
	long_game := make([]i16, 60 * 48000, context.allocator)
	defer delete(long_game)
	for i in 0 ..< len(long_game) do long_game[i] = i16((i + 7) % 1000) // a ramp to tell samples apart
	game := clipvideo.tail_align_track(long_game, 48000, 30.0)
	testing.expect_value(t, len(game), 30 * 48000)
	testing.expect_value(t, game[0], i16(7)) // sample 1_440_000, 7 before the ramp wraps
	testing.expect(t, &game[0] == &long_game[1_440_000], "the 48 kHz game track starts 30 s in")

	long_voice := make([]i16, 60 * 16000, context.allocator)
	defer delete(long_voice)
	for i in 0 ..< len(long_voice) do long_voice[i] = i16(i % 1000)
	voice := clipvideo.tail_align_track(long_voice, 16000, 30.0)
	testing.expect_value(t, len(voice), 30 * 16000)
	testing.expect(t, &voice[0] == &long_voice[480_000], "the 16 kHz voice track starts 30 s in")

	// a track no longer than the video starts at its beginning; nothing to align is
	// returned as it is
	short_track := []i16{1, 2, 3}
	aligned_short := clipvideo.tail_align_track(short_track, 48000, 30.0)
	testing.expect_value(t, len(aligned_short), 3)
	testing.expect(t, &aligned_short[0] == &short_track[0])
	testing.expect_value(t, len(clipvideo.tail_align_track(nil, 48000, 30.0)), 0)
	testing.expect_value(t, len(clipvideo.tail_align_track(long_game, 0, 30.0)), len(long_game))

	// a 5-tick (5/60 s) clip: two video frames at 30 fps are 1/15 s, so audio's first
	// 1/60 s (800 frames at 48 kHz) goes and the rest is the video's length
	five := make([]i16, 4000, context.allocator) // 5/60 s at 48 kHz
	defer delete(five)
	clipped := clipvideo.tail_align_track(five, 48000, 2.0 / 30.0)
	testing.expect_value(t, len(clipped), 3200)
	testing.expect(t, &clipped[0] == &five[800])

	// the aligned tracks mix to the video's length
	padded_voice := make([]i16, 60 * 16000, context.allocator)
	defer delete(padded_voice)
	mixed := clipvideo.mix_audio(
		clipvideo.tail_align_track(padded_voice, 16000, 30.0),
		game,
		16000,
		48000,
		clipvideo.CLIPVIDEO_RATE,
		clipvideo.audio_frame_count(30.0),
	)
	defer delete(mixed)
	testing.expect_value(t, len(mixed), 30 * 48000)
	testing.expect_value(t, mixed[0], i16(6)) // game 7 at 0.9, the voice is silence
}

// The windowed player and the clip editor open a clip by decoding its MJPEG frames with
// stb_image. A release whose static raylib carries a JPEG-less stb_image shadows Odin's
// own copy of stbi_load_from_memory and fails here, even though the rest of the game
// runs (raylib 6.0 ships with SUPPORT_FILEFORMAT_JPG off, so CI builds raylib with JPEG
// on). Encode a real clip frame with the game's encoder and decode it back.
@(test)
clipvideo_decodes_clip_jpeg_frames :: proc(t: ^testing.T) {
	W, H :: 48, 32
	rgba := make([]u8, W * H * 4, context.allocator)
	defer delete(rgba)
	for y in 0 ..< H {
		for x in 0 ..< W {
			i := (y * W + x) * 4
			rgba[i] = u8(x * 5)
			rgba[i + 1] = u8(y * 7)
			rgba[i + 2] = 128
			rgba[i + 3] = 255
		}
	}
	jpeg := match.clip_jpeg_encode_rgba(raw_data(rgba), W, H, 85, context.allocator)
	defer delete(jpeg)
	testing.expect(t, len(jpeg) > 0, "the clip's JPEG encoder wrote a frame")

	pixels, w, h, ok := clipvideo.decode_jpeg(jpeg)
	testing.expect(t, ok, "a clip's JPEG frame decodes (the linked stb_image must include JPEG)")
	if !ok do return
	defer stb.image_free(raw_data(pixels))
	testing.expect_value(t, w, W)
	testing.expect_value(t, h, H)
	testing.expect_value(t, len(pixels), W * H * 4)
	testing.expect_value(t, pixels[3], u8(255)) // straight RGBA: opaque
	center := ((H / 2) * W + W / 2) * 4
	testing.expect(t, math.abs(f32(pixels[center]) - f32(rgba[center])) <= 32, "decoded red is near the encoded red")
	testing.expect(t, math.abs(f32(pixels[center + 1]) - f32(rgba[center + 1])) <= 32, "decoded green is near the encoded green")
}

@(test)
clipvideo_stereo_wav_and_mix :: proc(t: ^testing.T) {
	// mono stays mono in both channels; stereo keeps its two sides
	mono := cv_wav([]i16{1000, -1000}, 16000, 1)
	defer delete(mono)
	stereo, mono_rate, mono_ok := clipvideo.wav_decode_stereo(mono, context.temp_allocator)
	testing.expect(t, mono_ok, "mono WAV decodes as stereo")
	testing.expect_value(t, mono_rate, 16000)
	testing.expect_value(t, len(stereo), 4)
	testing.expect_value(t, stereo[0], i16(1000))
	testing.expect_value(t, stereo[1], i16(1000))
	testing.expect_value(t, stereo[2], i16(-1000))
	testing.expect_value(t, stereo[3], i16(-1000))

	both := cv_wav([]i16{100, 200, 300, 400}, 48000, 2)
	defer delete(both)
	wide, wide_rate, wide_ok := clipvideo.wav_decode_stereo(both, context.temp_allocator)
	testing.expect(t, wide_ok, "stereo WAV decodes")
	testing.expect_value(t, wide_rate, 48000)
	testing.expect_value(t, len(wide), 4)
	testing.expect_value(t, wide[0], i16(100))
	testing.expect_value(t, wide[1], i16(200))
	testing.expect_value(t, wide[2], i16(300))
	testing.expect_value(t, wide[3], i16(400))

	// voice at 1.0, game at 0.9, the sum clamped; each channel keeps its side
	voice := []i16{1000, 2000, 1000, 2000}
	game := []i16{1000, 0, 0, 1000}
	mix := clipvideo.mix_audio_stereo(voice, game, 48000, 48000, 48000, 2, context.temp_allocator)
	testing.expect_value(t, len(mix), 4)
	testing.expect_value(t, mix[0], i16(1900))
	testing.expect_value(t, mix[1], i16(2000))
	testing.expect_value(t, mix[2], i16(1000))
	testing.expect_value(t, mix[3], i16(2900))

	// silence when there is neither track
	silent := clipvideo.mix_audio_stereo(nil, nil, 0, 0, 48000, 3, context.temp_allocator)
	testing.expect_value(t, len(silent), 6)
	for v in silent do testing.expect_value(t, v, i16(0))

	// a track longer than the video is tail-aligned by whole frames: 4 seconds of 2 Hz
	// stereo under a 2-second video keeps its last 2 seconds
	aligned := clipvideo.tail_align_stereo([]i16{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}, 2, 2.0)
	testing.expect_value(t, len(aligned), 8)
	testing.expect_value(t, aligned[0], i16(9))
	testing.expect_value(t, aligned[7], i16(16))
}
