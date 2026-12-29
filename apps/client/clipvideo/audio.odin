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

// A span of the video's timeline, in seconds: [start, end).
Time_Span :: struct {
	start, end: f64,
}

// A PCM WAV cut to `spans` (seconds on the video's timeline) and joined in the order
// given, as a standard PCM WAV with the same rate, channels and 16-bit samples as the
// input: the clip editor keeps the voice and game tracks matching the cut video. A track
// longer than `video_duration` is tail-aligned first (the same rule tail_align_track
// uses for playback); a track shorter than the video is padded with silence over the
// selected spans. False when the WAV isn't 16-bit PCM mono/stereo or nothing is selected.
// The returned bytes are allocated with `allocator`; the caller owns them.
wav_cut_segments :: proc(data: []u8, spans: []Time_Span, video_duration: f64, allocator := context.allocator) -> (out: []u8, ok: bool) {
	if len(data) < 12 || string(data[0:4]) != "RIFF" || string(data[8:12]) != "WAVE" do return nil, false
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
				size = len(data) - body
			} else {
				break
			}
		}
		switch id {
		case "fmt ":
			if size < 16 do return nil, false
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
	if !fmt_found || !data_found || format != 1 || bits != 16 do return nil, false
	if channels < 1 || channels > 2 || rate_u32 == 0 || rate_u32 > 384000 do return nil, false
	rate := int(rate_u32)
	ch := int(channels)
	frame_bytes := 2 * ch
	total_frames := data_size / frame_bytes
	if total_frames <= 0 do return nil, false

	// The video's end and this track's end line up when the track is longer.
	audio_duration := f64(total_frames) / f64(rate)
	skip := 0
	if video_duration > 0 && audio_duration > video_duration {
		skip = int(math.round((audio_duration - video_duration) * f64(rate)))
		if skip < 0 do skip = 0
		if skip > total_frames do skip = total_frames
	}
	// Spans are clamped to the video's own length; samples past a shorter track's end
	// become silence, so an edit never shortens the audio relative to the video.
	max_frame := total_frames
	if video_duration > 0 {
		max_frame = int(math.round(video_duration * f64(rate)))
	}
	if max_frame < 0 do max_frame = 0

	// The output frames each span takes, clamped to the video's length.
	Span_Cut :: struct { start, count: int }
	cuts := make([dynamic]Span_Cut, 0, len(spans), context.temp_allocator)
	total_out := 0
	for span in spans {
		if span.end <= span.start do continue
		s := int(math.round(max(span.start, 0) * f64(rate)))
		e := int(math.round(max(span.end, 0) * f64(rate)))
		s = clamp(s, 0, max_frame)
		e = clamp(e, 0, max_frame)
		if e <= s do continue
		append(&cuts, Span_Cut{s, e - s})
		total_out += e - s
	}
	if total_out <= 0 do return nil, false

	out_size := 44 + total_out * frame_bytes
	buf := make([]u8, out_size, allocator)
	copy(buf[0:4], "RIFF")
	put_le_u32(buf, 4, u32(36 + total_out * frame_bytes))
	copy(buf[8:12], "WAVE")
	copy(buf[12:16], "fmt ")
	put_le_u32(buf, 16, 16)
	put_le_u16(buf, 20, 1) // PCM
	put_le_u16(buf, 22, channels)
	put_le_u32(buf, 24, rate_u32)
	put_le_u32(buf, 28, u32(rate * frame_bytes)) // byte rate
	put_le_u16(buf, 32, u16(frame_bytes))        // block align
	put_le_u16(buf, 34, 16)                      // bits per sample
	copy(buf[36:40], "data")
	put_le_u32(buf, 40, u32(total_out * frame_bytes))
	// The data starts zeroed (make zeroes it): missing samples stay silence.
	dst_frame := 0
	for cut in cuts {
		for i in 0 ..< cut.count {
			src_frame := skip + cut.start + i
			if src_frame >= 0 && src_frame < total_frames {
				src := data_at + src_frame * frame_bytes
				dst := 44 + (dst_frame + i) * frame_bytes
				copy(buf[dst:dst + frame_bytes], data[src:src + frame_bytes])
			}
		}
		dst_frame += cut.count
	}
	return buf, true
}

@(private = "file")
put_le_u16 :: proc(out: []u8, at: int, v: u16) {
	out[at] = u8(v)
	out[at + 1] = u8(v >> 8)
}

@(private = "file")
put_le_u32 :: proc(out: []u8, at: int, v: u32) {
	for i in 0 ..< 4 do out[at + i] = u8(v >> (8 * u32(i)))
}

// A PCM WAV file read as interleaved stereo 16-bit samples (mono duplicated into both
// channels, stereo kept as it is), any sample rate; false, with no samples, on anything
// else. The samples are allocated with `allocator`; the caller owns them.
wav_decode_stereo :: proc(data: []u8, allocator := context.allocator) -> (samples: []i16, rate: int, ok: bool) {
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
				size = len(data) - body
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
	out := make([]i16, frames * 2, allocator)
	for i in 0 ..< frames {
		base := data_at + i * 2 * ch
		if ch == 1 {
			s := le_i16(data, base)
			out[2 * i] = s
			out[2 * i + 1] = s
		} else {
			out[2 * i] = le_i16(data, base)
			out[2 * i + 1] = le_i16(data, base + 2)
		}
	}
	return out, int(rate_u32), true
}

// The part of an interleaved stereo track that belongs under a video `duration`
// seconds long, tail-aligned like tail_align_track: a track longer than the video
// starts that much into itself. The result is a slice of `samples`, nothing copied.
tail_align_stereo :: proc(samples: []i16, rate: int, duration: f64) -> []i16 {
	frames := len(samples) / 2
	if frames <= 0 || rate <= 0 || duration <= 0 do return samples
	seconds := f64(frames) / f64(rate)
	if seconds <= duration do return samples[:frames * 2]
	skip := int(math.round((seconds - duration) * f64(rate)))
	if skip <= 0 do return samples[:frames * 2]
	if skip >= frames do return samples[frames * 2:]
	return samples[skip * 2:]
}

// Output frame `i`, channel `c` (0 left, 1 right) of interleaved stereo `src`, sampled
// at `out_rate` from `in_rate`: linear interpolation, zero past the end.
@(private = "file")
resampled_stereo_at :: proc(src: []i16, in_rate, out_rate, i, c: int) -> f64 {
	frames := len(src) / 2
	q := i64(i) * i64(in_rate)
	at := int(q / i64(out_rate))
	if at < 0 || at >= frames do return 0
	rem := int(q % i64(out_rate))
	frac := f64(rem) / f64(out_rate)
	a := f64(src[2 * at + c])
	b := a
	if at + 1 < frames do b = f64(src[2 * (at + 1) + c])
	return a + (b - a) * frac
}

// `voice` (interleaved stereo s16 at `voice_rate`) and `game` (interleaved stereo s16 at
// `game_rate`) mixed into `frames` interleaved stereo frames at `out_rate`: voice at
// 1.0, game at 0.9, the sum rounded and clamped. Either source may be empty or have rate
// 0; with neither the result is `frames` of silence. The caller owns the result.
mix_audio_stereo :: proc(voice, game: []i16, voice_rate, game_rate, out_rate: int, frames: int, allocator := context.allocator) -> []i16 {
	if frames <= 0 do return make([]i16, 0, allocator)
	out := make([]i16, frames * 2, allocator)
	if out_rate <= 0 do return out
	use_voice := len(voice) >= 2 && voice_rate > 0
	use_game := len(game) >= 2 && game_rate > 0
	if !use_voice && !use_game do return out
	for i in 0 ..< frames {
		for c in 0 ..< 2 {
			acc: f64 = 0
			if use_voice do acc += resampled_stereo_at(voice, voice_rate, out_rate, i, c) * CLIPVIDEO_VOICE_GAIN
			if use_game do acc += resampled_stereo_at(game, game_rate, out_rate, i, c) * CLIPVIDEO_GAME_GAIN
			out[2 * i + c] = mix_to_i16(acc)
		}
	}
	return out
}
