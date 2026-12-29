package client_test

// The clip's voice timeline and WAV helpers (match/clips.odin) and the demo WAV path
// (demo/play.odin): a clip's voice is as long as its demo, mixed where streams overlap,
// trimmed without losing what the kept recordings need, and written as a PCM WAV.

import "core:encoding/endian"
import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:testing"

import "../../apps/client/demo"
import "../../apps/client/match"
import "../../apps/client/menu"
import "../../core/utils"

@(private = "file")
clip_frame :: proc(value: i16) -> []u8 {
	data := make([]u8, 640)
	bits := u16(value)
	for i in 0 ..< 320 {
		data[2 * i] = u8(bits & 0xFF)
		data[2 * i + 1] = u8(bits >> 8)
	}
	return data
}

@(test)
clip_wav_roundtrip :: proc(t: ^testing.T) {
	samples := []i16{0, 1, -1, 32767, -32768, 1234, -5678, 320}
	wav := match.clip_wav_encode(samples, context.allocator)
	defer delete(wav)
	testing.expect_value(t, len(wav), match.CLIP_WAV_HEADER + 2 * len(samples))
	testing.expect_value(t, string(wav[0:4]), "RIFF")
	testing.expect_value(t, string(wav[8:12]), "WAVE")
	testing.expect_value(t, string(wav[12:16]), "fmt ")
	testing.expect_value(t, string(wav[36:40]), "data")
	rate, rate_ok := endian.get_u32(wav[24:28], .Little)
	testing.expect(t, rate_ok)
	testing.expect_value(t, rate, u32(16000))
	channels, channels_ok := endian.get_u16(wav[22:24], .Little)
	testing.expect(t, channels_ok)
	testing.expect_value(t, channels, u16(1))
	bits, bits_ok := endian.get_u16(wav[34:36], .Little)
	testing.expect(t, bits_ok)
	testing.expect_value(t, bits, u16(16))
	size, size_ok := endian.get_u32(wav[40:44], .Little)
	testing.expect(t, size_ok)
	testing.expect_value(t, size, u32(2 * len(samples)))

	back, back_rate, decoded := match.clip_wav_decode(wav, context.allocator)
	defer delete(back)
	testing.expect(t, decoded, "the WAV reads back")
	testing.expect_value(t, back_rate, 16000)
	testing.expect_value(t, len(back), len(samples))
	for sample, i in samples do testing.expect_value(t, back[i], sample)

	// not a WAV, and a non-WAV header, are refused without samples
	empty, _, bad := match.clip_wav_decode([]u8{1, 2, 3}, context.allocator)
	testing.expect(t, !bad && len(empty) == 0, "short data is not a WAV")
}

@(test)
clip_voice_timeline_mixes_trims_and_pads :: proc(t: ^testing.T) {
	c: match.Clips
	defer match.clips_voice_begin(&c, 0) // frees the timeline
	match.clips_voice_begin(&c, 100)

	// tick 101 ends at sample 266; the microphone's first frame starts at 0
	match.clips_voice_advance(&c, 101)
	testing.expect_value(t, len(c.voice.samples), 266)
	mic_a := clip_frame(1000)
	defer delete(mic_a)
	match.clips_voice_mix(&c, 101, 0, mic_a)
	testing.expect_value(t, len(c.voice.samples), 320)

	// tick 102 ends at sample 533: the microphone continues end to end, and a teammate
	// speaking now starts where the 20 ms frame ends
	match.clips_voice_advance(&c, 102)
	mic_b := clip_frame(200)
	defer delete(mic_b)
	heard := clip_frame(300)
	defer delete(heard)
	match.clips_voice_mix(&c, 102, 0, mic_b)
	match.clips_voice_mix(&c, 102, 1, heard)
	testing.expect_value(t, len(c.voice.samples), 640)
	testing.expect_value(t, c.voice.samples[0], i16(1000))
	testing.expect_value(t, c.voice.samples[212], i16(1000))
	testing.expect_value(t, c.voice.samples[213], i16(1300)) // both streams mixed
	testing.expect_value(t, c.voice.samples[319], i16(1300))
	testing.expect_value(t, c.voice.samples[320], i16(500))
	testing.expect_value(t, c.voice.samples[532], i16(500))
	testing.expect_value(t, c.voice.samples[533], i16(200)) // the teammate's frame ended
	testing.expect_value(t, c.voice.samples[639], i16(200))

	// a tick with no voice is silence to the present
	match.clips_voice_advance(&c, 103)
	testing.expect_value(t, len(c.voice.samples), 800)
	testing.expect_value(t, c.voice.samples[700], i16(0))

	// a segment begun at 100 for 3 ticks is 800 samples long, exactly as long as the demo
	whole := match.clips_voice_extract(&c, 100, 3, context.allocator)
	defer delete(whole)
	testing.expect_value(t, len(whole), 800)
	testing.expect_value(t, whole[0], i16(1000))
	testing.expect_value(t, whole[213], i16(1300))
	testing.expect_value(t, whole[533], i16(200))
	testing.expect_value(t, whole[799], i16(0))

	// a segment begun at 101 for 1 tick is sliced from its own start
	part := match.clips_voice_extract(&c, 101, 1, context.allocator)
	defer delete(part)
	testing.expect_value(t, len(part), 267)
	testing.expect_value(t, part[0], i16(1300)) // sample 266 is in both streams' overlap
	testing.expect_value(t, part[54], i16(500))
	testing.expect_value(t, part[266], i16(500))

	// trimming to the oldest kept recording drops the prefix but keeps every active slice
	match.clips_voice_trim(&c, 101)
	testing.expect_value(t, c.voice.base, u64(266))
	part_again := match.clips_voice_extract(&c, 101, 1, context.allocator)
	defer delete(part_again)
	testing.expect_value(t, len(part_again), 267)
	for sample, i in part do testing.expect_value(t, part_again[i], sample)

	// past the timeline's end the slice is padded with silence; before its start too
	padded := match.clips_voice_extract(&c, 102, 2, context.allocator) // to tick 104, sample 1066
	defer delete(padded)
	testing.expect_value(t, len(padded), 533)
	testing.expect_value(t, padded[0], i16(200))
	testing.expect_value(t, padded[266], i16(0)) // sample 799, the last written
	testing.expect_value(t, padded[532], i16(0)) // and silence after it
}

@(test)
clip_voice_mix_saturates :: proc(t: ^testing.T) {
	c: match.Clips
	defer match.clips_voice_begin(&c, 0)
	match.clips_voice_begin(&c, 0)
	high := clip_frame(32767)
	defer delete(high)
	low := clip_frame(-32768)
	defer delete(low)
	// two streams over the same samples: the mix clips at the 16-bit ends
	match.clips_voice_mix(&c, 1, 0, high)
	match.clips_voice_mix(&c, 1, 1, high)
	testing.expect_value(t, c.voice.samples[0], i16(32767))
	match.clips_voice_begin(&c, 0)
	match.clips_voice_mix(&c, 1, 0, low)
	match.clips_voice_mix(&c, 1, 1, low)
	testing.expect_value(t, c.voice.samples[0], i16(-32768))
}

@(test)
clip_audio_tick_sample_matches_demo_time :: proc(t: ^testing.T) {
	testing.expect_value(t, match.clip_audio_tick_sample(60, 16000), 16000) // one second
	testing.expect_value(t, match.clip_audio_tick_sample(900, 16000), 240000) // a 15 s clip
	testing.expect_value(t, match.clip_audio_tick_sample(0, 16000), 0)
}

@(test)
clip_voice_written_beside_the_demo :: proc(t: ^testing.T) {
	PATH :: "test_clips/clip_voice.wav"
	defer os.remove_all("test_clips")
	c: match.Clips
	defer match.clips_voice_begin(&c, 0)
	match.clips_voice_begin(&c, 0)
	frame := clip_frame(1234)
	defer delete(frame)
	match.clips_voice_mix(&c, 1, 0, frame) // 320 samples at the start of tick 1
	match.clips_voice_advance(&c, 6) // 6 ticks = 1600 samples
	testing.expect(t, match.clip_write_voice(&c, PATH, 0, 6), "the voice track is written")
	data, err := os.read_entire_file(PATH, context.allocator)
	testing.expect(t, err == nil, "the WAV is readable back")
	defer delete(data)
	back, rate, ok := match.clip_wav_decode(data, context.allocator)
	defer delete(back)
	testing.expect(t, ok, "it is a PCM WAV")
	testing.expect_value(t, rate, 16000)
	testing.expect_value(t, len(back), 1600) // as long as the 6-tick demo
	testing.expect_value(t, back[0], i16(1234))
	testing.expect_value(t, back[319], i16(1234))
	testing.expect_value(t, back[320], i16(0)) // then silence, written as such
	testing.expect_value(t, back[1599], i16(0))
	// and the playback side reads the same file (the stream itself only starts on a live
	// audio device, which a headless test doesn't open)
	testing.expect(t, match.clip_audio_load(PATH), "the voice track loads for playback")
	match.clip_audio_unload()
}

@(test)
clip_wav_path_is_the_demo_stem :: proc(t: ^testing.T) {
	testing.expect_value(t, demo.wav_path("clip_2026-01-02_03-04-05_ctf_Ash"), "demos/clip_2026-01-02_03-04-05_ctf_Ash.wav")
	testing.expect_value(t, demo.wav_path("demos/clip_2026-01-02_03-04-05_ctf_Ash.srdm"), "demos/clip_2026-01-02_03-04-05_ctf_Ash.wav")
	testing.expect_value(t, demo.wav_path("demos/community_7"), "demos/community_7.wav")
	testing.expect_value(t, demo.avi_path("clip_2026-01-02_03-04-05_ctf_Ash"), "demos/clip_2026-01-02_03-04-05_ctf_Ash.avi")
	testing.expect_value(t, demo.avi_path("demos/community_7.srdm"), "demos/community_7.avi")
	testing.expect_value(t, demo.game_audio_path("clip_2026-01-02_03-04-05_ctf_Ash"), "demos/clip_2026-01-02_03-04-05_ctf_Ash.game.wav")
	testing.expect_value(t, demo.game_audio_path("demos/community_7.srdm"), "demos/community_7.game.wav")
	testing.expect_value(t, demo.mp4_path("clip_2026-01-02_03-04-05_ctf_Ash"), "demos/clip_2026-01-02_03-04-05_ctf_Ash.mp4")
	testing.expect_value(t, demo.clip_meta_path("demos/community_7.srdm"), "demos/community_7.clip")
	// and it is a path the filesystem can take
	_ = os.exists(demo.wav_path("clip_test"))
	_ = os.exists(demo.avi_path("clip_test"))
	_ = os.exists(demo.game_audio_path("clip_test"))
	_ = os.exists(demo.mp4_path("clip_test"))
	_ = os.exists(demo.clip_meta_path("clip_test"))
}

// The platform's clip contract, as the client reads it: the list with a featured clip or
// null, the clip fields (the JSON `map` into `map_name`), and the upload body's fields
// (`map` again, voice omitted when there is none).
@(test)
clip_platform_json_shapes :: proc(t: ^testing.T) {
	LIST :: `{"clips":[{"id":7,"title":"Mint ace","author":"tino","account_id":3,"map":"ctf_Mint","duration_seconds":15,"created_at":1700000000,"week":"2023-W46","demo_size":1234,"voice_size":48044,"video_size":12345,"source_size":54321,"game_audio_size":6789,"has_voice":true,"has_video":true,"has_source":true,"has_game_audio":true,"mine":true,"reported":false}],"featured":null,"week":"2023-W46","max_per_player":1,"uploaded":1}`
	list_json := LIST
	list: menu.Clips_Wire_List
	err := json.unmarshal(transmute([]u8)list_json, &list, allocator = context.temp_allocator)
	testing.expect(t, err == nil, "the list reply reads")
	testing.expect_value(t, len(list.clips), 1)
	testing.expect_value(t, list.clips[0].id, i64(7))
	testing.expect_value(t, list.clips[0].map_name, "ctf_Mint")
	testing.expect_value(t, list.clips[0].has_voice, true)
	testing.expect_value(t, list.clips[0].has_video, true)
	testing.expect_value(t, list.clips[0].has_source, true)
	testing.expect_value(t, list.clips[0].has_game_audio, true)
	testing.expect_value(t, list.clips[0].source_size, i64(54321))
	testing.expect_value(t, list.clips[0].game_audio_size, i64(6789))
	testing.expect_value(t, list.clips[0].video_size, i64(12345))
	testing.expect_value(t, list.clips[0].mine, true)
	testing.expect_value(t, list.featured.id, i64(0))
	testing.expect_value(t, list.max_per_player, i32(1))
	testing.expect_value(t, list.uploaded, i32(1))
	testing.expect_value(t, list.week, "2023-W46")

	FEATURED :: `{"clips":[],"featured":{"id":9,"title":"Week clip","author":"a","account_id":4,"map":"ctf_Ash","duration_seconds":30,"created_at":1700001000,"week":"2023-W46","demo_size":1,"voice_size":0,"video_size":0,"source_size":999,"game_audio_size":0,"has_voice":false,"has_video":false,"has_source":true,"has_game_audio":false,"mine":false,"reported":true},"week":"2023-W46","max_per_player":1,"uploaded":0}`
	featured_json := FEATURED
	with_featured: menu.Clips_Wire_List
	err = json.unmarshal(transmute([]u8)featured_json, &with_featured, allocator = context.temp_allocator)
	testing.expect(t, err == nil, "the featured reply reads")
	testing.expect_value(t, with_featured.featured.id, i64(9))
	testing.expect_value(t, with_featured.featured.title, "Week clip")
	testing.expect_value(t, with_featured.featured.reported, true)
	testing.expect_value(t, with_featured.featured.has_source, true)
	testing.expect_value(t, with_featured.featured.has_game_audio, false)
	testing.expect_value(t, with_featured.featured.source_size, i64(999))
	testing.expect_value(t, len(with_featured.clips), 0)

	// An older answer without the source/game-audio fields still reads: they default to
	// false, so such a clip keeps the full-screen replay path.
	LEGACY :: `{"clips":[{"id":8,"title":"Old clip","author":"tino","account_id":3,"map":"ctf_Ash","duration_seconds":15,"created_at":1700000000,"week":"2023-W46","demo_size":10,"voice_size":0,"has_voice":false,"mine":false,"reported":false}],"featured":null,"week":"2023-W46","max_per_player":1,"uploaded":0}`
	legacy_json := LEGACY
	legacy: menu.Clips_Wire_List
	testing.expect_value(t, json.unmarshal(transmute([]u8)legacy_json, &legacy, allocator = context.temp_allocator), nil)
	testing.expect_value(t, legacy.clips[0].has_source, false)
	testing.expect_value(t, legacy.clips[0].has_game_audio, false)
	testing.expect_value(t, legacy.clips[0].has_video, false)
	testing.expect_value(t, legacy.clips[0].source_size, i64(0))
	testing.expect_value(t, legacy.clips[0].game_audio_size, i64(0))

	// The wire's fields land in the page's clip info, the source/game-audio flags included.
	info: menu.Clips_Info
	menu.clips_info_from_wire(&info, list.clips[0])
	testing.expect_value(t, utils.short_string_text(&info.title), "Mint ace")
	testing.expect_value(t, utils.short_string_text(&info.map_name), "ctf_Mint")
	testing.expect_value(t, info.has_voice, true)
	testing.expect_value(t, info.has_video, true)
	testing.expect_value(t, info.has_source, true)
	testing.expect_value(t, info.has_game_audio, true)
	testing.expect_value(t, info.source_size, i64(54321))
	testing.expect_value(t, info.game_audio_size, i64(6789))

	body := menu.Clips_Wire_Upload{title = "Mint ace", map_name = "ctf_Mint", duration_seconds = 15, demo_base64 = "U1JETQ=="}
	raw, jerr := json.marshal(body, allocator = context.temp_allocator)
	testing.expect(t, jerr == nil, "the upload body marshals")
	text := string(raw)
	testing.expect(t, strings.contains(text, `"map":"ctf_Mint"`), "map is sent as the platform's `map` field")
	testing.expect(t, strings.contains(text, `"demo_base64":"U1JETQ=="`), "the demo is sent base64")
	testing.expect(t, strings.contains(text, `"duration_seconds":15`), "the duration is sent")
	testing.expect(t, !strings.contains(text, "voice_base64"), "no voice field when there is no voice")
	testing.expect(t, !strings.contains(text, "video_base64"), "no video field when there is no video")
	testing.expect(t, !strings.contains(text, "video_start_ms"), "no video start when there is no video")

	with_video := menu.Clips_Wire_Upload_Video {
		title            = "Mint ace",
		map_name         = "ctf_Mint",
		duration_seconds = 15,
		demo_base64      = "U1JETQ==",
		voice_base64      = "UklGRg==",
		video_base64      = "UklGRg==",
		mp4_base64        = "AAAA",
		game_audio_base64 = "UklGRg==",
		video_start_ms    = 90000,
	}
	video_raw, video_err := json.marshal(with_video, allocator = context.temp_allocator)
	testing.expect(t, video_err == nil, "the upload body with video marshals")
	video_text := string(video_raw)
	testing.expect(t, strings.contains(video_text, `"video_base64":"UklGRg=="`), "the AVI is sent base64")
	testing.expect(t, strings.contains(video_text, `"mp4_base64":"AAAA"`), "the client-encoded MP4 is sent base64")
	testing.expect(t, strings.contains(video_text, `"video_start_ms":90000`), "the video start offset is sent")
	testing.expect(t, strings.contains(video_text, `"voice_base64":"UklGRg=="`), "the voice is still sent")
	testing.expect(t, strings.contains(video_text, `"game_audio_base64":"UklGRg=="`), "the game audio is sent with the video")

	// A clip with video but no game audio omits the field.
	no_game := menu.Clips_Wire_Upload_Video {
		title            = "Mint ace",
		map_name         = "ctf_Mint",
		duration_seconds = 15,
		demo_base64      = "U1JETQ==",
		video_base64     = "UklGRg==",
	}
	no_game_raw, no_game_err := json.marshal(no_game, allocator = context.temp_allocator)
	testing.expect(t, no_game_err == nil, "the video without game audio marshals")
	testing.expect(t, !strings.contains(string(no_game_raw), "game_audio_base64"), "no game audio field when there is none")
	testing.expect(t, !strings.contains(string(no_game_raw), "mp4_base64"), "no MP4 field when there is none (an old-style upload)")
}

// A community clip's cached files in demos/: the paths the windowed player and the older
// replay read, and which of them are still missing. A file already on disk is reused and
// never downloaded again; RETRY forgets the source files but keeps the demo fallback.
@(private = "file")
clip_media_test_cleanup :: proc(name: string) {
	_ = os.remove(demo.avi_path(name))
	_ = os.remove(demo.game_audio_path(name))
	_ = os.remove(demo.wav_path(name))
	_ = os.remove(demo.demo_path(name))
}

@(test)
clip_media_cache_paths_and_reuse :: proc(t: ^testing.T) {
	NAME :: "community_990001"
	_ = os.make_directory_all("demos")
	clip_media_test_cleanup(NAME)
	defer clip_media_test_cleanup(NAME)

	testing.expect_value(t, menu.clip_community_name(990001), NAME)
	testing.expect_value(t, menu.clip_media_path(NAME, .Avi), "demos/community_990001.avi")
	testing.expect_value(t, menu.clip_media_path(NAME, .Game), "demos/community_990001.game.wav")
	testing.expect_value(t, menu.clip_media_path(NAME, .Voice), "demos/community_990001.wav")
	testing.expect_value(t, menu.clip_media_path(NAME, .Demo), "demos/community_990001.srdm")

	// Nothing cached: the windowed player needs the source AVI, its game audio and its
	// voice; the demo is not part of that set.
	missing := menu.clip_media_missing(NAME, .Source, true, true)
	testing.expect(t, .Avi in missing)
	testing.expect(t, .Game in missing)
	testing.expect(t, .Voice in missing)
	testing.expect(t, .Demo not_in missing)
	// A clip without voice or game audio only needs the AVI.
	missing = menu.clip_media_missing(NAME, .Source, false, false)
	testing.expect(t, .Avi in missing)
	testing.expect(t, .Game not_in missing)
	testing.expect(t, .Voice not_in missing)

	// The game audio cached, the AVI and voice not: only those two are fetched.
	testing.expect_value(t, os.write_entire_file(demo.game_audio_path(NAME), "game"), nil)
	missing = menu.clip_media_missing(NAME, .Source, true, true)
	testing.expect(t, .Avi in missing)
	testing.expect(t, .Voice in missing)
	testing.expect(t, .Game not_in missing, "a cached file is never downloaded again")

	// Everything cached: nothing left to fetch, across runs.
	testing.expect_value(t, os.write_entire_file(demo.avi_path(NAME), "avi"), nil)
	testing.expect_value(t, os.write_entire_file(demo.wav_path(NAME), "voice"), nil)
	testing.expect_value(t, menu.clip_media_missing(NAME, .Source, true, true), menu.Clip_Media_Flags{})
	testing.expect_value(t, menu.clip_media_missing(NAME, .Source, false, false), menu.Clip_Media_Flags{})

	// The older clip's full-screen replay needs the demo and (when it has one) the voice;
	// the voice already cached is reused, only the demo is missing.
	missing = menu.clip_media_missing(NAME, .Demo, true, false)
	testing.expect(t, .Demo in missing)
	testing.expect(t, .Voice not_in missing)
	testing.expect_value(t, os.write_entire_file(demo.demo_path(NAME), "demo"), nil)
	testing.expect_value(t, menu.clip_media_missing(NAME, .Demo, true, false), menu.Clip_Media_Flags{})
	testing.expect(t, .Demo not_in menu.clip_media_missing(NAME, .Demo, false, false))

	// RETRY after a video that couldn't be opened forgets the source files (AVI, game
	// audio, voice) but keeps the demo for the full-screen fallback.
	menu.clip_media_forget_source(NAME)
	testing.expect(t, !os.exists(demo.avi_path(NAME)))
	testing.expect(t, !os.exists(demo.game_audio_path(NAME)))
	testing.expect(t, !os.exists(demo.wav_path(NAME)))
	testing.expect(t, os.exists(demo.demo_path(NAME)), "the demo is left for the full-screen replay")
	missing = menu.clip_media_missing(NAME, .Source, true, true)
	testing.expect(t, .Avi in missing && .Game in missing && .Voice in missing)
}

// Which way a clip plays: the windowed overlay when it has a video source (a community
// clip's has_source, a local clip's .avi), the full-screen replay otherwise.
@(test)
clips_play_mode_is_source_or_replay :: proc(t: ^testing.T) {
	testing.expect_value(t, menu.clips_play_mode(true), menu.Clips_Play_Mode.Overlay)
	testing.expect_value(t, menu.clips_play_mode(false), menu.Clips_Play_Mode.Replay)
}

// The media summary and clock the rows and the overlay show.
@(test)
clips_media_text_and_clock :: proc(t: ^testing.T) {
	testing.expect_value(t, menu.clips_media_text(true, true, true), "voice · video · game audio")
	testing.expect_value(t, menu.clips_media_text(true, false, false), "voice")
	testing.expect_value(t, menu.clips_media_text(false, true, false), "video")
	testing.expect_value(t, menu.clips_media_text(false, false, true), "game audio")
	testing.expect_value(t, menu.clips_media_text(false, false, false), "")
	testing.expect_value(t, menu.clip_clock_text(0), "0:00")
	testing.expect_value(t, menu.clip_clock_text(5.9), "0:05")
	testing.expect_value(t, menu.clip_clock_text(65), "1:05")
	testing.expect_value(t, menu.clip_clock_text(-2), "0:00")
}

// The overlay's video keeps 16:9 and leaves room for the title above and the controls
// below at every view width.
@(test)
clip_overlay_video_size_stays_16_9 :: proc(t: ^testing.T) {
	for view_w in ([]f32{320, 640, 853, 1200}) {
		w, h := menu.clip_overlay_video_size(view_w)
		testing.expectf(t, abs(w - h * 16 / 9) < 0.01, "16:9 at view width %v: %v x %v", view_w, w, h)
		testing.expectf(t, w <= max(view_w - 120, 160) + 0.01, "fits the view width %v", view_w)
		testing.expectf(t, h <= 300 + 0.01, "leaves room for the title and controls at %v", view_w)
	}
}

// The shared Player wrapper is safe with nothing open: closing twice, updating, toggling
// and asking where it is never touch the window or the audio device.
@(test)
clip_player_wrapper_closed_is_safe :: proc(t: ^testing.T) {
	menu.clip_player_close()
	menu.clip_player_close()
	testing.expect(t, !menu.clip_player_is_open())
	testing.expect(t, !menu.clip_player_playing())
	testing.expect(t, !menu.clip_player_ended())
	testing.expect_value(t, menu.clip_player_position(), f32(0))
	testing.expect_value(t, menu.clip_player_duration(), f32(0))
	menu.clip_player_toggle()
	menu.clip_player_update()
	testing.expect(t, !menu.clip_modal_active())
	menu.clip_media_end_frame()
}
