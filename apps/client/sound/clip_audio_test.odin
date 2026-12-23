package sound

// The clip's game-audio recorder: a voice's samples placed in the 48 kHz stereo timeline,
// loops wrapping and one-shots ending, pan and gain, the rolling trim, extraction, and
// the WAV it writes. Driven on a zero Sound with no audio device.

import "core:math"
import "core:os"
import "core:testing"

@(private = "file")
clip_test_sound :: proc() -> ^Sound {
	s := new(Sound)
	s.clip_audio.tick_base = 0
	return s
}

@(private = "file")
clip_test_voice :: proc(s: ^Sound, slot: int, frames: [][2]f32, rate: int, loop: bool, gain, pan: f32) {
	v := &s.voices[slot]
	v^ = {}
	v.sample.frames = frames
	v.sample.rate = rate
	v.loop = loop
	v.rec_active = true
	v.rec_pos = 0
	v.rec_gain = gain
	v.rec_pan = pan
}

@(test)
clip_audio_mixes_pan_and_gain :: proc(t: ^testing.T) {
	s := clip_test_sound()
	defer {
		clip_audio_clear(&s.clip_audio)
		free(s)
	}
	frames := make([][2]f32, 800)
	defer delete(frames)
	for &f in frames do f = {0.5, -0.5}
	clip_audio_begin(s, 0)
	// centre pan: both channels at cos/sin(45°) of the sample
	clip_test_voice(s, 0, frames, CLIP_AUDIO_RATE, false, 1, 0)
	clip_audio_advance(s, 1) // one tick = 800 frames
	out := clip_audio_extract(s, 0, 1, context.allocator)
	defer delete(out)
	testing.expect_value(t, len(out), 1600)
	want_l := i16(math.round(f32(0.5) * f32(math.cos(math.PI * 0.25)) * 32767))
	want_r := i16(math.round(f32(-0.5) * f32(math.sin(math.PI * 0.25)) * 32767))
	testing.expect(t, abs(int(out[0]) - int(want_l)) <= 1, "left is the sample at centre pan")
	testing.expect(t, abs(int(out[1]) - int(want_r)) <= 1, "right is the sample at centre pan")

	// hard left: the right channel gets nothing
	clip_audio_begin(s, 0)
	clip_test_voice(s, 0, frames, CLIP_AUDIO_RATE, false, 1, -1)
	clip_audio_advance(s, 1)
	left := clip_audio_extract(s, 0, 1, context.allocator)
	defer delete(left)
	testing.expect(t, abs(int(left[0]) - int(i16(math.round(f32(0.5) * 32767)))) <= 1, "hard left is the whole sample")
	testing.expect_value(t, left[1], i16(0))

	// two voices add together
	clip_audio_begin(s, 0)
	clip_test_voice(s, 0, frames, CLIP_AUDIO_RATE, false, 1, -1)
	frames2 := make([][2]f32, 800)
	defer delete(frames2)
	for &f in frames2 do f = {0.25, 0.25}
	clip_test_voice(s, 1, frames2, CLIP_AUDIO_RATE, false, 1, 1) // hard right
	clip_audio_advance(s, 1)
	mixed := clip_audio_extract(s, 0, 1, context.allocator)
	defer delete(mixed)
	testing.expect(t, abs(int(mixed[0]) - int(i16(math.round(f32(0.5) * 32767)))) <= 1, "left voice untouched")
	testing.expect(t, abs(int(mixed[1]) - int(i16(math.round(f32(0.25) * 32767)))) <= 1, "right has the second voice")
}

@(test)
clip_audio_one_shot_ends_and_loops_wrap :: proc(t: ^testing.T) {
	s := clip_test_sound()
	defer {
		clip_audio_clear(&s.clip_audio)
		free(s)
	}
	// a 100-frame one-shot: only the first 100 output frames carry it
	shot := make([][2]f32, 100)
	defer delete(shot)
	for &f in shot do f = {1, 1}
	clip_audio_begin(s, 0)
	clip_test_voice(s, 0, shot, CLIP_AUDIO_RATE, false, 1, 0)
	clip_audio_advance(s, 1)
	// still playing after 800 output frames? no: the cursor stopped at its end
	testing.expect(t, !s.voices[0].rec_active, "a finished one-shot stops recording")
	out := clip_audio_extract(s, 0, 1, context.allocator)
	defer delete(out)
	testing.expect(t, out[2 * 50] != 0, "the middle of the one-shot is heard")
	testing.expect_value(t, out[2 * 200], i16(0)) // and silence after it

	// a 4-frame loop fills the whole tick, round and round
	loop_frames := [][2]f32{{0.5, 0.5}, {0.25, 0.25}, {0.125, 0.125}, {0.0, 0.0}}
	clip_audio_begin(s, 0)
	clip_test_voice(s, 0, loop_frames, CLIP_AUDIO_RATE, true, 1, 0)
	clip_audio_advance(s, 1)
	looped := clip_audio_extract(s, 0, 1, context.allocator)
	defer delete(looped)
	testing.expect(t, s.voices[0].rec_active, "a loop keeps recording")
	testing.expect(t, looped[2 * 799] != 0 || looped[2 * 798] != 0, "the loop plays to the end of the tick")
}

@(test)
clip_audio_trim_keeps_the_window :: proc(t: ^testing.T) {
	s := clip_test_sound()
	defer {
		clip_audio_clear(&s.clip_audio)
		free(s)
	}
	frames := make([][2]f32, 800)
	defer delete(frames)
	for &f in frames do f = {0.5, 0.5}
	clip_audio_begin(s, 10)
	clip_test_voice(s, 0, frames, CLIP_AUDIO_RATE, true, 1, -1) // a loop keeps the window sounding
	clip_audio_advance(s, 20) // 10 ticks = 8000 frames
	out := clip_audio_extract(s, 10, 10, context.allocator)
	defer delete(out)
	testing.expect_value(t, len(out), 10 * CLIP_AUDIO_TICK_FRAMES * 2)
	clip_audio_trim(s, 15) // drop the first five ticks
	testing.expect_value(t, len(s.clip_audio.frames), 5 * CLIP_AUDIO_TICK_FRAMES)
	trimmed := clip_audio_extract(s, 15, 5, context.allocator)
	defer delete(trimmed)
	testing.expect_value(t, len(trimmed), 5 * CLIP_AUDIO_TICK_FRAMES * 2)
	testing.expect(t, trimmed[0] != 0, "the window after the trim is still heard")
	// before the kept window: silence, not stale data
	old := clip_audio_extract(s, 10, 5, context.allocator)
	defer delete(old)
	testing.expect_value(t, old[0], i16(0))
}

@(test)
clip_audio_wav_has_the_right_header :: proc(t: ^testing.T) {
	samples := []i16{100, -100, 200, -200}
	wav := clip_audio_wav_encode(samples, context.allocator)
	defer delete(wav)
	testing.expect_value(t, string(wav[0:4]), "RIFF")
	testing.expect_value(t, string(wav[8:12]), "WAVE")
	testing.expect_value(t, string(wav[12:16]), "fmt ")
	testing.expect_value(t, u16(u16(wav[20]) | u16(wav[21]) << 8), u16(1)) // PCM
	testing.expect_value(t, u16(u16(wav[22]) | u16(wav[23]) << 8), u16(2)) // stereo
	testing.expect_value(t, u32(u32(wav[24]) | u32(wav[25]) << 8 | u32(wav[26]) << 16 | u32(wav[27]) << 24), u32(CLIP_AUDIO_RATE))
	testing.expect_value(t, u16(u16(wav[34]) | u16(wav[35]) << 8), u16(16))
	testing.expect_value(t, len(wav), 44 + len(samples) * 2)
}

@(test)
clip_audio_save_writes_a_wav_and_skips_silence :: proc(t: ^testing.T) {
	DIR :: "test_clip_audio"
	defer os.remove_all(DIR)
	s := clip_test_sound()
	defer {
		clip_audio_clear(&s.clip_audio)
		free(s)
	}
	frames := make([][2]f32, 800)
	defer delete(frames)
	for &f in frames do f = {0.5, -0.5}
	clip_audio_begin(s, 100)
	clip_test_voice(s, 0, frames, CLIP_AUDIO_RATE, false, 1, 0)
	clip_audio_advance(s, 101)
	testing.expect(t, clip_audio_save(s, DIR + "/game.wav", 100, 1), "a sounding segment is saved")
	data, err := os.read_entire_file(DIR + "/game.wav", context.allocator)
	testing.expect(t, err == nil, "the saved WAV is readable")
	if err == nil {
		defer delete(data)
		testing.expect_value(t, string(data[0:4]), "RIFF")
		testing.expect_value(t, string(data[8:12]), "WAVE")
	}
	// a segment with no recorded frames is silent: nothing to save
	testing.expect(t, !clip_audio_save(s, DIR + "/silent.wav", 500, 1), "a silent segment is not written")
}
