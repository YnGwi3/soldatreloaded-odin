package sound

// Recording the game's own sound for a clip's web video.
//
// Every voice the sound engine starts is also mixed into a rolling 48 kHz stereo timeline
// in step with the clip's ticks: one tick is 800 frames. The mix uses the same samples,
// gains and pans the engine plays, but is plain arithmetic, so it works even when no
// audio device is open (the game is silent then, and so is the mix). A clip writes the
// part of the timeline that covers its demo segment to <stem>.game.wav; the platform
// muxes it under the team voice behind the web video. In-game replay is untouched: it
// plays the demo's own live sounds and only the voice WAV, so nothing is heard twice.

import "core:math"
import "core:os"
import "core:path/filepath"

import sim "../../../core/game"
import "../../../core/utils"

CLIP_AUDIO_RATE :: 48000
CLIP_AUDIO_TICK_FRAMES :: CLIP_AUDIO_RATE / sim.TICK_RATE // 800 frames a tick, exactly
CLIP_AUDIO_MAX_SECONDS :: 35 // the oldest segment still kept, plus its step
CLIP_AUDIO_MAX_FRAMES :: CLIP_AUDIO_MAX_SECONDS * CLIP_AUDIO_RATE
CLIP_AUDIO_MAX_BYTES :: 10 << 20 // the platform takes a game WAV at most this big

Clip_Audio :: struct {
	frames:    [dynamic][2]f32, // the rolling timeline from `base`
	base:      u64, // the timeline sample of frames[0]
	tick_base: u32, // the tick of timeline sample 0
}

// Mixes one playing voice into the timeline's frames [first, last): loops wrap round and
// a one-shot stops when its sample ends. The voice's gain and pan are constant over the
// advance, so the pan is worked out once here rather than per frame.
@(private = "file")
clip_audio_mix_voice :: proc(a: ^Clip_Audio, voice: ^Voice, first, last: int) {
	n := len(voice.sample.frames)
	if !voice.rec_active || n == 0 || voice.sample.rate <= 0 do return
	angle := (clamp(voice.rec_pan, -1, 1) + 1) * math.PI * 0.25
	lg := voice.rec_gain * math.cos(angle)
	rg := voice.rec_gain * math.sin(angle)
	step := f64(voice.sample.rate) / f64(CLIP_AUDIO_RATE)
	pos := voice.rec_pos
	for i in first ..< last {
		at := int(pos)
		if !voice.loop && at >= n {
			voice.rec_active = false
			break
		}
		frac := f32(pos - math.floor(pos))
		at %= n
		next := at + 1
		if next >= n do next = 0 if voice.loop else at
		frame := voice.sample.frames[at] + (voice.sample.frames[next] - voice.sample.frames[at]) * frac
		a.frames[i].x += frame.x * lg
		a.frames[i].y += frame.y * rg
		pos += step
	}
	voice.rec_pos = pos
	if !voice.loop && pos >= f64(n) do voice.rec_active = false
}

// The timeline starts over at `tick` (a new round, or clips turned on): no earlier sound
// is part of it, and no voice already playing is carried into it.
clip_audio_begin :: proc(s: ^Sound, tick: u32) {
	a := &s.clip_audio
	clear(&a.frames)
	a.base = 0
	a.tick_base = tick
	for &voice in s.voices do voice.rec_active = false
}

clip_audio_clear :: proc(a: ^Clip_Audio) {
	delete(a.frames)
	a^ = {}
}

// Mixes the voices from the end of the timeline up to `tick`, so the timeline always
// covers every tick the clip's demos do. Called once a tick, before the tick's sounds
// start, so a sound plays from the tick that made it.
clip_audio_advance :: proc(s: ^Sound, tick: u32) {
	a := &s.clip_audio
	if tick <= a.tick_base do return
	target := u64(tick - a.tick_base) * CLIP_AUDIO_TICK_FRAMES
	end := a.base + u64(len(a.frames))
	if target <= end do return
	if target - end > 10 * CLIP_AUDIO_RATE { // a discontinuity: start over here
		clear(&a.frames)
		a.base = 0
		a.tick_base = tick
		return
	}
	old := len(a.frames)
	resize(&a.frames, int(target - a.base))
	for i in old ..< len(a.frames) do a.frames[i] = {}
	// Only the voices that are actually sounding are mixed: the old per-frame walk over
	// all 256 voices cost ~1.7 ms a tick even in silence, every tick of every online round.
	for &voice in s.voices {
		if voice.rec_active do clip_audio_mix_voice(a, &voice, old, len(a.frames))
	}
}

// Lets go of the timeline before `keep_tick`, and keeps at most the maximum window.
clip_audio_trim :: proc(s: ^Sound, keep_tick: u32) {
	a := &s.clip_audio
	if keep_tick <= a.tick_base do return
	keep := u64(keep_tick - a.tick_base) * CLIP_AUDIO_TICK_FRAMES
	end := a.base + u64(len(a.frames))
	if keep > end do keep = end
	if end - keep > CLIP_AUDIO_MAX_FRAMES do keep = end - CLIP_AUDIO_MAX_FRAMES
	if keep <= a.base do return
	drop := int(keep - a.base)
	if drop >= len(a.frames) {
		clear(&a.frames)
		a.base = keep
		return
	}
	copy(a.frames[:len(a.frames) - drop], a.frames[drop:])
	resize(&a.frames, len(a.frames) - drop)
	a.base = keep
}

// The game audio of a demo segment `ticks` long begun at `began`: 48 kHz stereo s16le,
// exactly as long as the demo, silence where the timeline has nothing. The caller owns
// the slice.
clip_audio_extract :: proc(s: ^Sound, began, ticks: u32, allocator := context.temp_allocator) -> []i16 {
	a := &s.clip_audio
	count := int(ticks) * CLIP_AUDIO_TICK_FRAMES
	out := make([]i16, count * 2, allocator)
	if count == 0 || began < a.tick_base do return out
	start := u64(began - a.tick_base) * CLIP_AUDIO_TICK_FRAMES
	end := a.base + u64(len(a.frames))
	for i in 0 ..< count {
		at := start + u64(i)
		if at < a.base || at >= end do continue
		f := a.frames[int(at - a.base)]
		out[2 * i] = i16(clamp(f.x, -1, 1) * 32767)
		out[2 * i + 1] = i16(clamp(f.y, -1, 1) * 32767)
	}
	return out
}

@(private = "file")
clip_audio_put_u16 :: proc(out: []u8, at: int, v: u16) {
	out[at], out[at + 1] = u8(v), u8(v >> 8)
}

@(private = "file")
clip_audio_put_u32 :: proc(out: []u8, at: int, v: u32) {
	for i in 0 ..< 4 do out[at + i] = u8(v >> (8 * u32(i)))
}

// `samples` as a canonical PCM WAV: 48 kHz stereo s16le, 44-byte header.
clip_audio_wav_encode :: proc(samples: []i16, allocator := context.temp_allocator) -> []u8 {
	data_size := len(samples) * 2
	out := make([]u8, 44 + data_size, allocator)
	copy(out[0:], "RIFF")
	clip_audio_put_u32(out, 4, u32(36 + data_size))
	copy(out[8:], "WAVE")
	copy(out[12:], "fmt ")
	clip_audio_put_u32(out, 16, 16)
	clip_audio_put_u16(out, 20, 1) // PCM
	clip_audio_put_u16(out, 22, 2) // stereo
	clip_audio_put_u32(out, 24, CLIP_AUDIO_RATE)
	clip_audio_put_u32(out, 28, CLIP_AUDIO_RATE * 2 * 2)
	clip_audio_put_u16(out, 32, 4)
	clip_audio_put_u16(out, 34, 16)
	copy(out[36:], "data")
	clip_audio_put_u32(out, 40, u32(data_size))
	for v, i in samples do clip_audio_put_u16(out, 44 + 2 * i, u16(v))
	return out
}

// Writes the game audio of the demo segment `began`, `ticks` to `wav_path`. False when
// the segment is silent (nothing to hear) or couldn't be written; the caller removes any
// stale file.
clip_audio_save :: proc(s: ^Sound, wav_path: string, began, ticks: u32) -> bool {
	if s == nil do return false
	samples := clip_audio_extract(s, began, ticks, context.temp_allocator)
	peak := 0
	for v in samples {
		a := abs(int(v))
		if a > peak do peak = a
	}
	if peak == 0 do return false
	wav := clip_audio_wav_encode(samples, context.temp_allocator)
	if len(wav) > CLIP_AUDIO_MAX_BYTES do return false
	_ = os.make_directory_all(filepath.dir(wav_path))
	return utils.write_file(wav_path, wav)
}
