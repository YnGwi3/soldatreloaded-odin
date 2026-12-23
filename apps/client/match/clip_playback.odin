package match

import "core:os"

import rl "vendor:raylib"

import sim "../../../core/game"

// A demo's voice track, played in step with the demo. A clip written by clip_save has a
// WAV beside its .srdm (demo.wav_path); when a demo starts, that WAV is decoded into 16
// kHz mono s16 and streamed through raylib's audio as the demo runs:
//
//   start   the stream begins at the demo's tick, its first buffers queued at once
//   pause   demo_pause, the demo bar, an open escape menu: the stream is paused
//   resume  it continues where it stopped, the demo's clock where it left it
//   seek    demo_tick/demo_tick_r and the bar's timeline: short seeks inside a frame are
//           detected by `clip_audio_invalidate` and the stream is restarted at the tick
//           the demo was taken to; seeking, and the 8x fast-forward, play silent and
//           start again at the tick they stop on
//   end     match_end unloads the stream and the samples
//
// The audio device is raylib's (the game's sounds'), and the stream is fed by the main
// thread as raylib consumes it, exactly as raylib's own AudioStream API asks. It is not
// placed like a world sound: a clip's voice plays flat, at full level.

CLIP_AUDIO_CHUNK :: 4096 // frames in one raylib stream sub-buffer; sound_init's default too

Clip_Audio :: struct {
	loaded:      bool, // a WAV was read; `samples` may be played
	samples:     []i16, // decoded PCM, mono, at `rate`
	rate:        int,
	stream:      rl.AudioStream,
	stream_ok:   bool, // the raylib stream exists (the audio device was ready)
	cursor:      int, // next sample of `samples` to queue
	started:     bool, // the stream has been played at least once
	paused:      bool, // the stream is paused (paused or seeking)
	need_resync: bool, // restart at the demo's current tick on the next playable frame
	last_tick:   u32, // the demo tick the audio was last followed to
}

@(private = "file")
clip_audio: Clip_Audio

// Where `tick` of a demo falls in a WAV of `rate` samples a second: the demo runs at
// sim.TICK_RATE ticks a second.
clip_audio_tick_sample :: proc(tick: u32, rate: int) -> int {
	if rate <= 0 do return 0
	return int(u64(tick) * u64(rate) / sim.TICK_RATE)
}

// The WAV at `path` read and ready to play when a demo starts. False when there is none
// (an old demo, or a clip saved without voice): the demo then plays silent as before.
clip_audio_load :: proc(path: string) -> bool {
	clip_audio_unload()
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return false
	defer delete(data)
	samples, rate, ok := clip_wav_decode(data)
	if !ok || len(samples) == 0 {
		delete(samples)
		return false
	}
	a := &clip_audio
	a.samples = samples
	a.rate = rate
	a.loaded = true
	a.need_resync = true
	if rl.IsAudioDeviceReady() {
		// A stream's sub-buffers hold whatever default size is set when it is made; the
		// game's loops and this stream both feed 4096 frames at a time.
		rl.SetAudioStreamBufferSizeDefault(CLIP_AUDIO_CHUNK)
		a.stream = rl.LoadAudioStream(u32(rate), 16, 1)
		if rl.IsAudioStreamValid(a.stream) {
			rl.SetAudioStreamVolume(a.stream, 1.0)
			a.stream_ok = true
		}
	}
	return true
}

// The clip's voice let go: the stream stopped and unloaded, the samples freed. Safe with
// nothing loaded, so match_end can always call it.
clip_audio_unload :: proc() {
	a := &clip_audio
	if a.stream_ok {
		// raylib's StopAudioBuffer resets only a playing, unpaused buffer.
		rl.ResumeAudioStream(a.stream)
		rl.StopAudioStream(a.stream)
		rl.UnloadAudioStream(a.stream)
	}
	delete(a.samples)
	a^ = {}
}

// The demo was taken somewhere else (demo_seek, demo_tick, the bar): on the next frame
// that can play, the stream starts again at the tick the demo is at.
clip_audio_invalidate :: proc() {
	clip_audio.need_resync = true
	clip_audio_pause()
}

@(private = "file")
clip_audio_pause :: proc() {
	a := &clip_audio
	if !a.stream_ok || !a.started || a.paused do return
	rl.PauseAudioStream(a.stream)
	a.paused = true
}

@(private = "file")
clip_audio_resume :: proc() {
	a := &clip_audio
	if !a.stream_ok || !a.started || !a.paused do return
	rl.ResumeAudioStream(a.stream)
	a.paused = false
}

// The next buffers queued from `cursor`; the last one is padded with silence. Once all
// of the samples are queued the stream is left to drain and fall silent.
@(private = "file")
clip_audio_feed :: proc() {
	a := &clip_audio
	if !a.stream_ok do return
	if a.cursor >= len(a.samples) do return
	chunk: [CLIP_AUDIO_CHUNK]i16
	for rl.IsAudioStreamProcessed(a.stream) {
		for i in 0 ..< CLIP_AUDIO_CHUNK {
			at := a.cursor + i
			chunk[i] = a.samples[at] if at >= 0 && at < len(a.samples) else 0
		}
		rl.UpdateAudioStream(a.stream, &chunk[0], CLIP_AUDIO_CHUNK)
		if a.cursor < len(a.samples) {
			a.cursor += min(CLIP_AUDIO_CHUNK, len(a.samples) - a.cursor)
		}
		if a.cursor >= len(a.samples) do break
	}
}

// Start the stream at `sample` (clamped to the track): raylib's PlayAudioStream resets
// the buffers and the cursor, and both sub-buffers are filled before returning.
@(private = "file")
clip_audio_start_at :: proc(sample: int) {
	a := &clip_audio
	if !a.stream_ok do return
	a.cursor = clamp(sample, 0, len(a.samples))
	rl.PlayAudioStream(a.stream)
	a.started = true
	a.paused = false
	clip_audio_feed()
}

// Each frame of a demo, after its ticks: the stream paused, resumed, restarted or fed so
// it follows the demo's clock. `match.playback` holds the pause and seek the demo bar and
// the demo_pause/demo_tick commands asked for.
clip_audio_follow :: proc(match: ^Match) {
	a := &clip_audio
	if !a.loaded || !a.stream_ok do return
	if match.mode != .Demo {
		clip_audio_pause()
		return
	}
	p := &match.playback
	tick := demo_at(match)
	if p.seeking {
		clip_audio_pause()
		a.need_resync = true
		return
	}
	if p.paused || .Escape in match.hud.menus.open {
		clip_audio_pause()
		return
	}
	if p.speed != 1 {
		// fast-forward has no pitch-shifted voice: silent while it runs, back at 1x
		clip_audio_pause()
		a.need_resync = true
		return
	}
	if a.need_resync || !a.started || tick < a.last_tick {
		a.need_resync = false
		a.last_tick = tick
		clip_audio_start_at(clip_audio_tick_sample(tick, a.rate))
		return
	}
	a.last_tick = tick
	clip_audio_resume()
	// A stall or a jump forward can leave the stream behind the demo: catch it up.
	expected := clip_audio_tick_sample(tick, a.rate)
	if a.started && a.cursor + 2 * CLIP_AUDIO_CHUNK < expected {
		clip_audio_start_at(expected)
		return
	}
	clip_audio_feed()
}
