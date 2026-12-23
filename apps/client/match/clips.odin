package match

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

import sim "../../../core/game"
import network "../../../core/network"
import res "../../../core/resources"
import "../../../core/utils"
import "../demo"
import "../sound"

// Clips: the clip key saves the last demos.clip_seconds of the game as a demo. A demo
// can't begin at any byte of another (it begins with the round as the client had it,
// recorder_join), so a few recordings are kept in memory at once, a new one begun every
// clip_step and each let go once it is a step older than the clip: the clip is the one
// begun nearest to clip_seconds ago, so it runs from that long to a step longer. Online
// only, within a round: a new round lets them all go, as it ends a demo.

CLIP_SEGMENTS :: 8 // recordings kept at most: clip_step keeps them fewer

Clips :: struct {
	segments: [CLIP_SEGMENTS]Clip_Segment,
	round:    u16, // the line's round they are of
	ticks:    u32, // my ticks recorded, to time them by
	voice:    Clip_Voice, // the match's voice timeline, alongside the recordings
	video:    Clip_Video, // the match's rolling screen frames, for the clip's AVI
}

Clip_Segment :: struct {
	recorder: demo.Recorder,
	began:    u32, // Clips.ticks as it began
}

// ---------------------------------------------------------------------------------
// Voice timeline
//
// A clip carries the match's voice alongside its demo: the microphone frames sent
// (push-to-talk/open, self-mute respected, silence while off) and the teammates' frames
// heard, mixed into one 16 kHz mono s16 timeline. It is kept from tick `tick_base`
// (absolute sample 0) and covers, tick by tick, the same real time the demo does:
// 16000 samples a second, so a demo segment of N ticks is N * 16000 / 60 samples.
//
// Every voice stream (the microphone, and each player slot heard) has its own write
// cursor in that timeline. A 20 ms frame is added at its stream's cursor and the cursor
// moves on by 320 samples, so continuous speech lands end to end while a stream that was
// quiet snaps to the present when it speaks again. Different streams mix (sum) where
// they overlap. Ticks are 60 a second and frames 50 a second, so cursors drift within a
// frame of the tick clock and never accumulate an error.

CLIP_VOICE_RATE :: network.VOICE_RATE // 16000
CLIP_VOICE_FRAME :: network.VOICE_FRAME_SAMPLES // 320

Clip_Voice_Stream :: struct {
	cursor: u64, // next absolute sample to mix into, from `tick_base`
}

Clip_Voice :: struct {
	samples:   [dynamic]i16, // timeline; samples[0] is absolute sample `base`
	base:      u64,          // absolute sample index (from `tick_base`) of samples[0]
	tick_base: u32,          // the tick whose time is absolute sample 0
	streams:   [sim.MAX_PLAYERS + 1]Clip_Voice_Stream, // 0: microphone; 1 + slot: heard
}

// The absolute sample position of `tick` in the voice timeline.
@(private = "file")
clip_voice_sample_at :: proc(c: ^Clips, tick: u32) -> u64 {
	if tick <= c.voice.tick_base do return 0
	return u64(tick - c.voice.tick_base) * CLIP_VOICE_RATE / sim.TICK_RATE
}

@(private = "file")
clip_voice_add :: proc(a, b: i16) -> i16 {
	sum := i32(a) + i32(b)
	if sum > 32767 do return 32767
	if sum < -32768 do return -32768
	return i16(sum)
}

// The timeline begun anew at `tick`: the old one let go and absolute sample 0 at `tick`.
clips_voice_begin :: proc(c: ^Clips, tick: u32) {
	delete(c.voice.samples)
	c.voice = {tick_base = tick}
}

// The timeline covered up to `tick` with silence: what no frame said is silence.
clips_voice_advance :: proc(c: ^Clips, tick: u32) {
	now := clip_voice_sample_at(c, tick)
	if now <= c.voice.base do return
	need := int(now - c.voice.base)
	if need <= len(c.voice.samples) do return
	old := len(c.voice.samples)
	resize(&c.voice.samples, need)
	for i in old ..< need do c.voice.samples[i] = 0
}

// One 20 ms frame of one stream (0 the microphone, 1 + slot heard from that slot) mixed
// into the timeline at its cursor.
clips_voice_mix :: proc(c: ^Clips, tick: u32, stream: int, data: []u8) {
	if stream < 0 || stream >= len(c.voice.streams) do return
	count := len(data) / 2
	if count <= 0 do return
	now := clip_voice_sample_at(c, tick)
	st := &c.voice.streams[stream]
	// Quiet for a while: this frame ends now rather than where the stream left off.
	if st.cursor + u64(count) < now {
		st.cursor = now - u64(count) if now >= u64(count) else 0
	}
	rel := i64(st.cursor) - i64(c.voice.base)
	finish := rel + i64(count)
	if finish > 0 && finish > i64(len(c.voice.samples)) {
		old := len(c.voice.samples)
		resize(&c.voice.samples, int(finish))
		for i in old ..< int(finish) do c.voice.samples[i] = 0
	}
	for i in 0 ..< count {
		at := rel + i64(i)
		if at < 0 do continue
		sample := i16(u16(data[2 * i]) | (u16(data[2 * i + 1]) << 8))
		c.voice.samples[int(at)] = clip_voice_add(c.voice.samples[int(at)], sample)
	}
	st.cursor += u64(count)
}

// Let go of the timeline before `keep_tick`: what no recording that is still kept needs.
clips_voice_trim :: proc(c: ^Clips, keep_tick: u32) {
	keep := clip_voice_sample_at(c, keep_tick)
	if keep <= c.voice.base do return
	drop := int(min(keep - c.voice.base, u64(len(c.voice.samples))))
	if drop <= 0 {
		c.voice.base = keep
		return
	}
	if drop < len(c.voice.samples) {
		copy(c.voice.samples[:len(c.voice.samples) - drop], c.voice.samples[drop:])
		resize(&c.voice.samples, len(c.voice.samples) - drop)
		c.voice.base += u64(drop)
	} else {
		clear(&c.voice.samples)
		c.voice.base = keep
	}
}

// The voice of a demo segment `ticks` long begun at `began`, 16 kHz mono s16, exactly as
// long as the demo it goes with: missing samples (no voice, or early in the timeline) are
// silence; whatever lies past the segment is cut. The caller owns the slice.
clips_voice_extract :: proc(c: ^Clips, began, ticks: u32, allocator := context.temp_allocator) -> []i16 {
	start := clip_voice_sample_at(c, began)
	finish := clip_voice_sample_at(c, began + ticks)
	count := int(finish - start) if finish > start else 0
	out := make([]i16, count, allocator)
	if count == 0 do return out
	rel := i64(start) - i64(c.voice.base)
	for i in 0 ..< count {
		at := rel + i64(i)
		if at < 0 || at >= i64(len(c.voice.samples)) do continue
		out[i] = c.voice.samples[int(at)]
	}
	return out
}

// The segment's voice written as a WAV at `wav_path` (beside its demo, the same stem).
// False if it couldn't be written.
clip_write_voice :: proc(c: ^Clips, wav_path: string, began, ticks: u32) -> bool {
	samples := clips_voice_extract(c, began, ticks, context.temp_allocator)
	wav := clip_wav_encode(samples, context.temp_allocator)
	_ = os.make_directory_all(filepath.dir(wav_path))
	return utils.write_file(wav_path, wav)
}

// ---------------------------------------------------------------------------------
// WAV: standard PCM, 16-bit, mono, the clip's own rate

CLIP_WAV_HEADER :: 44

@(private = "file")
clip_put_u16 :: proc(out: []u8, v: u16) {
	out[0], out[1] = u8(v), u8(v >> 8)
}

@(private = "file")
clip_put_u32 :: proc(out: []u8, v: u32) {
	for i in 0 ..< 4 do out[i] = u8(v >> (8 * u32(i)))
}

@(private = "file")
clip_get_u16 :: proc(at: []u8) -> u16 {
	return u16(at[0]) | u16(at[1]) << 8
}

@(private = "file")
clip_get_u32 :: proc(at: []u8) -> u32 {
	return u32(at[0]) | u32(at[1]) << 8 | u32(at[2]) << 16 | u32(at[3]) << 24
}

@(private = "file")
clip_get_i16 :: proc(at: []u8) -> i16 {
	return i16(clip_get_u16(at))
}

// `samples` as a standard PCM WAV file: 16 kHz mono s16le, a 44-byte canonical header.
clip_wav_encode :: proc(samples: []i16, allocator := context.temp_allocator) -> []u8 {
	data_size := len(samples) * 2
	out := make([]u8, CLIP_WAV_HEADER + data_size, allocator)
	copy(out[0:], "RIFF")
	clip_put_u32(out[4:], u32(36 + data_size))
	copy(out[8:], "WAVE")
	copy(out[12:], "fmt ")
	clip_put_u32(out[16:], 16)
	clip_put_u16(out[20:], 1) // PCM
	clip_put_u16(out[22:], 1) // mono
	clip_put_u32(out[24:], CLIP_VOICE_RATE)
	clip_put_u32(out[28:], CLIP_VOICE_RATE * 2) // byte rate
	clip_put_u16(out[32:], 2) // block align
	clip_put_u16(out[34:], 16) // bits per sample
	copy(out[36:], "data")
	clip_put_u32(out[40:], u32(data_size))
	for sample, i in samples {
		bits := u16(sample)
		out[CLIP_WAV_HEADER + 2 * i] = u8(bits & 0xFF)
		out[CLIP_WAV_HEADER + 2 * i + 1] = u8(bits >> 8)
	}
	return out
}

// A standard PCM WAV read back: 16-bit, mono or stereo (mixed down), any sample rate.
// False if it isn't one, with `samples` nil. The caller owns the slice.
clip_wav_decode :: proc(data: []u8, allocator := context.allocator) -> (samples: []i16, rate: int, ok: bool) {
	if len(data) < 12 || string(data[:4]) != "RIFF" || string(data[8:12]) != "WAVE" do return
	format, channels, bits: u16
	rate_u32: u32
	fmt_found, data_found := false, false
	data_at, data_size := 0, 0
	for at := 12; at + 8 <= len(data); {
		id := string(data[at:at + 4])
		size := int(clip_get_u32(data[at + 4:]))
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
			if size < 16 do return
			format = clip_get_u16(data[body:])
			channels = clip_get_u16(data[body + 2:])
			rate_u32 = clip_get_u32(data[body + 4:])
			bits = clip_get_u16(data[body + 14:])
			fmt_found = true
		case "data":
			if !data_found {
				data_at, data_size, data_found = body, size, true
			}
		}
		at = body + size + (size & 1)
	}
	if !fmt_found || !data_found || format != 1 || bits != 16 do return
	if channels < 1 || channels > 2 || rate_u32 == 0 || rate_u32 > 384000 do return
	ch := int(channels)
	frames := data_size / (2 * ch)
	if frames <= 0 do return
	samples = make([]i16, frames, allocator)
	for i in 0 ..< frames {
		base := data_at + i * 2 * ch
		if ch == 1 {
			samples[i] = clip_get_i16(data[base:])
		} else {
			left := i32(clip_get_i16(data[base:]))
			right := i32(clip_get_i16(data[base + 2:]))
			samples[i] = i16((left + right) / 2)
		}
	}
	return samples, int(rate_u32), true
}

// The ticks between one recording's start and the next: five seconds, but longer for a
// long clip, so no more than CLIP_SEGMENTS are kept.
@(private = "file")
clip_step :: proc(seconds: i32) -> u32 {
	return u32(max(5, seconds / (CLIP_SEGMENTS - 2))) * sim.TICK_RATE
}

@(private = "package")
clip_seconds :: proc(match: ^Match) -> i32 {
	s := match.config.demos.clip_seconds
	return 0 if s <= 0 else clamp(s, 10, res.CLIP_SECONDS_MAX)
}

// Each frame, after the line's packets, before their frame mark: the old recordings let
// go, a new one begun when a step has gone by, and the frame marked in each.
clips_follow :: proc(match: ^Match) {
	c := &match.clips
	n := match.line
	seconds := clip_seconds(match)
	if seconds == 0 || n.round == 0 || n.round != c.round {
		clips_drop(match)
		c.round = n.round
		if seconds == 0 || n.round == 0 do return
	}
	step := clip_step(seconds)
	keep := u32(seconds) * sim.TICK_RATE + step
	newest: Maybe(u32)
	for &s in c.segments {
		if !demo.recording(&s.recorder) do continue
		if c.ticks - s.began > keep {
			demo.recorder_close(&s.recorder)
			continue
		}
		newest = max(newest.? or_else 0, s.began)
	}
	if began, any := newest.?; !any || c.ticks - began >= step {
		slot := clip_free_slot(c)
		header := demo.Header{date = time.to_unix_seconds(time.now()), slot = u8(n.slot), map_name = n.map_name}
		utils.short_string_set(&header.name, match.config.player.name)
		demo.recorder_open_memory(&slot.recorder, header)
		demo.recorder_join(&slot.recorder, n)
		slot.began = c.ticks
	}
	for &s in c.segments do demo.recorder_frame(&s.recorder)
	// the voice timeline only has to reach back to the oldest recording still kept
	keep_tick := c.ticks
	for &s in c.segments {
		if demo.recording(&s.recorder) && s.began < keep_tick do keep_tick = s.began
	}
	clips_voice_trim(c, keep_tick)
	// the clip video's preset, as the config has it now: a changed choice starts the
	// rolling video and its game audio over, and Off keeps neither
	changed, video_on := clip_video_configure(&c.video, match.config.demos.clip_video_quality)
	if changed && match.sounds != nil do sound.clip_audio_begin(match.sounds, c.ticks)
	if video_on {
		// the game audio timeline only has to reach back as far too (for the clip's video)
		if match.sounds != nil do sound.clip_audio_trim(match.sounds, keep_tick)
		// the rolling video only has to reach back min(clip_seconds, 30) seconds
		if window := clip_video_window_ticks(match); window > 0 {
			cutoff := u32(0) if c.ticks <= window else c.ticks - window
			clip_video_trim(c, cutoff)
		}
	}
}

// A slot to begin a recording in: a free one, or the oldest's.
@(private = "file")
clip_free_slot :: proc(c: ^Clips) -> ^Clip_Segment {
	oldest: ^Clip_Segment
	for &s in c.segments {
		if !demo.recording(&s.recorder) do return &s
		if oldest == nil || s.began < oldest.began do oldest = &s
	}
	demo.recorder_close(&oldest.recorder)
	return oldest
}

// A message the line brought, into each recording.
clips_packet :: proc(match: ^Match, data: []u8) {
	for &s in match.clips.segments do demo.recorder_packet(&s.recorder, data)
}

// After my tick, my part of it, into each.
clips_tick :: proc(match: ^Match, view: u32, command: sim.Command) {
	me := &match.game.world.soldiers[match.me]
	for &s in match.clips.segments do demo.recorder_tick(&s.recorder, view, command, match.input.aim, me if me.active else nil)
	match.clips.ticks += 1
}

// All let go: the round over, the line lost, the match ended.
clips_drop :: proc(match: ^Match) {
	for &s in match.clips.segments do demo.recorder_close(&s.recorder)
	clips_voice_begin(&match.clips, match.clips.ticks) // the next recordings start a new timeline
	video_on := clip_video_quality_on(match)
	// the game's own sounds are only kept for the clip's video; Off keeps none, and
	// whatever an earlier choice kept is let go
	v := &match.clips.video
	if video_on || len(v.frames) > 0 || v.armed {
		if match.sounds != nil do sound.clip_audio_begin(match.sounds, match.clips.ticks)
		clip_video_drop(v) // and the next frames a new rolling video
	}
}

// Whether the voice timeline is being kept now: online on a live line, in a round with
// clips on, the same round the clip recordings are of.
clips_voice_on :: proc(match: ^Match) -> bool {
	c := &match.clips
	if match.mode != .Online || match.line == nil do return false
	if clip_seconds(match) == 0 || c.round == 0 || c.round != match.line.round do return false
	return true
}

// clip: the last clip_seconds saved into demos/, as "clip_" and the date and the map.
clip_save :: proc(match: ^Match) {
	seconds := clip_seconds(match)
	if match.mode != .Online {
		client_say(match, "clip: join a game first")
		return
	}
	if seconds == 0 {
		client_say(match, "clip: clips are off (Clips, Clip length)")
		return
	}
	c := &match.clips
	want := u32(seconds) * sim.TICK_RATE
	// the youngest begun at least the clip's length ago; else, early in the round, the oldest
	picked: ^Clip_Segment
	for &s in c.segments {
		if !demo.recording(&s.recorder) do continue
		age, best := c.ticks - s.began, c.ticks - (picked.began if picked != nil else c.ticks)
		switch {
		case picked == nil:            picked = &s
		case age >= want && best < want: picked = &s // long enough, where the one picked isn't
		case age >= want:              if age < best do picked = &s // both long enough: the nearer the length
		case best < want:              if age > best do picked = &s // neither: the longer
		}
	}
	if picked == nil || picked.recorder.ticks == 0 {
		client_say(match, "clip: nothing to clip yet")
		return
	}
	name := strings.concatenate({"clip_", demo.default_name(utils.short_string_text(&match.line.map_name))}, context.temp_allocator)
	path := demo.demo_path(name)
	_ = os.remove(demo.edit_path(path)) // a new clip of this name is unedited
	if !demo.recorder_save(&picked.recorder, path) {
		hud_warn(match, "Could not write the clip %s", path)
		return
	}
	// the voice beside it, the same stem, as long as the demo: silence when there was none
	duration := picked.recorder.ticks
	voice_path := demo.wav_path(path)
	voice_ok := clip_write_voice(c, voice_path, picked.began, duration)
	if !voice_ok {
		_ = os.remove(voice_path) // no stale voice from an earlier clip of the same name
		hud_warn(match, "Could not write the clip's voice track %s", voice_path)
	}
	// the video beside it too, the last seconds on screen for the website's player. Off
	// keeps the demo and voice alone, with no web video and no game audio, and lets go of
	// any stale files of an earlier clip of the same name
	video_on := clip_video_quality_on(match)
	video_path := demo.avi_path(path)
	game_path := demo.game_audio_path(path)
	video_ok, game_ok := false, false
	if video_on {
		_, video_ok = clip_write_video(c, video_path, picked.began, duration, clip_video_window_ticks(match))
		if !video_ok do _ = os.remove(video_path) // no stale video from an earlier clip of the same name
		// the game's own sounds beside it, for the website's video only (in-game replay
		// plays the demo's live sounds and only the voice WAV)
		game_ok = sound.clip_audio_save(match.sounds, game_path, picked.began, duration)
		if !game_ok do _ = os.remove(game_path)
	} else {
		_ = os.remove(video_path)
		_ = os.remove(game_path)
	}
	voice_text := "voice" if voice_ok else "no voice"
	if game_ok do voice_text = "voice+game" if voice_ok else "game audio"
	video_text := "clip video off" if !video_on else "video" if video_ok else "no video"
	client_say(match, "Clip saved: %s (%s, %s, %s)", path, demo.ticks_text(duration), voice_text, video_text)
}
