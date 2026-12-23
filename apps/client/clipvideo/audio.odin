package clipvideo

// The clip's soundtrack. The voice track (16 kHz mono s16le) and the game's own sounds
// (48 kHz stereo s16le) come as two WAVs beside the video; both are decoded to mono and
// mixed into one 48 kHz mono s16 track as long as the video: voice at full level, game
// at 0.9, the sum clamped. The AVI is the tail of the clip's demo while the WAVs cover
// the whole segment, so a track longer than the video is tail-aligned to it first.
// A missing or unreadable track is simply absent; with neither the clip plays silent.
// The mixed track is what player_update feeds the raylib stream, 4096 frames at a time.
//
// This file is pure: WAV bytes in, samples out, no file or audio device opened. The
// player reads the files and plays the result.

import "core:math"

CLIPVIDEO_RATE :: 48000 // the mixed track's sample rate
CLIPVIDEO_VOICE_GAIN :: 1.0
CLIPVIDEO_GAME_GAIN :: 0.9
CLIPVIDEO_MAX_AUDIO_SECONDS :: 300 // the longest soundtrack the player mixes

// A PCM WAV file read as mono 16-bit samples: 16-bit PCM, mono or stereo (the two
// channels averaged), any sample rate; false, with no samples, on anything else. The
// samples are allocated with `allocator`; the caller owns them.
wav_decode :: proc(data: []u8, allocator := context.allocator) -> (samples: []i16, rate: int, ok: bool) {
	if len(data) < 12 || string(data[0:4]) != "RIFF" || string(data[8:12]) != "WAVE" do return nil, 0, false
	format, channels, bits: u16
	rate_u32: u32
	fmt_found, data_found := false, false
	data_at, data_size := 0, 0
	for at := 12; at + 8 <= len(data); {
		id := string(data[at:at + 4])
		size := int(le_u32(data, at + 4))
		body := at + 8
		if size < 0 do break
		if body + size > len(data) {
			if id == "data" {
				size = len(data) - body // a data chunk cut short still has what it has
			} else {
				break
			}
		}
		switch id {
		case "fmt ":
			if size < 16 do return nil, 0, false
			format = le_u16(data, body)
			channels = le_u16(data, body + 2)
			rate_u32 = le_u32(data, body + 4)
			bits = le_u16(data, body + 14)
			fmt_found = true
		case "data":
			if !data_found {
				data_at, data_size, data_found = body, size, true
			}
		}
		next := body + size + (size & 1)
		if next <= at do break
		at = next
	}
	if !fmt_found || !data_found || format != 1 || bits != 16 do return nil, 0, false
	if channels < 1 || channels > 2 || rate_u32 == 0 || rate_u32 > 384000 do return nil, 0, false
	ch := int(channels)
	frames := data_size / (2 * ch)
	if frames <= 0 do return nil, 0, false
	out := make([]i16, frames, allocator)
	for i in 0 ..< frames {
		base := data_at + i * 2 * ch
		if ch == 1 {
			out[i] = le_i16(data, base)
		} else {
			left := i32(le_i16(data, base))
			right := i32(le_i16(data, base + 2))
			out[i] = i16((left + right) / 2) // stereo downmix: the channels' average
		}
	}
	return out, int(rate_u32), true
}

// `voice` (mono s16 at `voice_rate`) and `game` (mono s16 at `game_rate`) mixed into
// `frames` samples at `out_rate`: each track resampled linearly to `out_rate`, the
// voice at 1.0 and the game at 0.9, the sum rounded and clamped to an i16. Samples past
// the end of a source are silence (the last sample interpolates towards zero); either
// source may be empty or have rate 0, and with neither the result is `frames` of
// silence. The returned slice is allocated with `allocator`; the caller owns it.
mix_audio :: proc(voice, game: []i16, voice_rate, game_rate, out_rate: int, frames: int, allocator := context.allocator) -> []i16 {
	if frames <= 0 do return make([]i16, 0, allocator)
	out := make([]i16, frames, allocator)
	if out_rate <= 0 do return out
	use_voice := len(voice) > 0 && voice_rate > 0
	use_game := len(game) > 0 && game_rate > 0
	if !use_voice && !use_game do return out
	for i in 0 ..< frames {
		acc: f64 = 0
		if use_voice do acc += resampled_at(voice, voice_rate, out_rate, i) * CLIPVIDEO_VOICE_GAIN
		if use_game do acc += resampled_at(game, game_rate, out_rate, i) * CLIPVIDEO_GAME_GAIN
		out[i] = mix_to_i16(acc)
	}
	return out
}

// Output frame `i`'s value from `src`: the exact source position i * in_rate / out_rate
// and linear interpolation between its two nearest samples; zero once past the end.
@(private = "file")
resampled_at :: proc(src: []i16, in_rate, out_rate, i: int) -> f64 {
	q := i64(i) * i64(in_rate)
	at := int(q / i64(out_rate))
	if at < 0 || at >= len(src) do return 0
	rem := int(q % i64(out_rate))
	frac := f64(rem) / f64(out_rate)
	a := f64(src[at])
	b := f64(0)
	if at + 1 < len(src) do b = f64(src[at + 1])
	return a + (b - a) * frac
}

@(private = "file")
mix_to_i16 :: proc(v: f64) -> i16 {
	r := math.round(v)
	if r > 32767 do return 32767
	if r < -32768 do return -32768
	return i16(r)
}

// The part of a decoded track that belongs under a video `duration` seconds long. A
// clip's AVI is the tail of its demo (at most its last 30 seconds) while the voice and
// game WAVs cover the whole demo segment, so a track longer than the video starts that
// much into itself, its end lining up with the video's end; a track no longer than the
// video starts at its beginning. The result is a slice of `samples`, nothing copied.
tail_align_track :: proc(samples: []i16, rate: int, duration: f64) -> []i16 {
	if len(samples) == 0 || rate <= 0 || duration <= 0 do return samples
	seconds := f64(len(samples)) / f64(rate)
	if seconds <= duration do return samples
	skip := int(math.round((seconds - duration) * f64(rate)))
	if skip <= 0 do return samples
	if skip >= len(samples) do return samples[len(samples):]
	return samples[skip:]
}

// The frames of 48 kHz mono the mixed track holds for a video `duration` seconds long:
// the video's length in samples, rounded, at most CLIPVIDEO_MAX_AUDIO_SECONDS.
audio_frame_count :: proc(duration: f64) -> int {
	if duration <= 0 do return 0
	seconds := duration
	if seconds > f64(CLIPVIDEO_MAX_AUDIO_SECONDS) do seconds = f64(CLIPVIDEO_MAX_AUDIO_SECONDS)
	return int(math.round(seconds * f64(CLIPVIDEO_RATE)))
}
