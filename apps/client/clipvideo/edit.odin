package clipvideo

// Cutting a clip's video and soundtrack to selected segments, for the Clips tab's
// editor. The selections are runs of video frames in the original order; each run is
// joined to the next with the gaps dropped, and the voice and game WAVs are cut to the
// same spans (after tail-aligning a full-length soundtrack to the video, as playback
// does). The demo is not touched: the full-screen replay keeps the original demo.

import "core:math"
import "core:slice"

// A selected run of video frames, [start, end), in the original clip's frames.
Frame_Range :: struct {
	start, end: int,
}

// The ranges clamped to `frame_count`, sorted and merged where they overlap or touch.
// Empty ranges are dropped. Allocated with `allocator`; the caller owns the result
// (delete(ranges, allocator)); nil when nothing is selected.
normalize_ranges :: proc(ranges: []Frame_Range, frame_count: int, allocator := context.allocator) -> []Frame_Range {
	if frame_count <= 0 || len(ranges) == 0 do return nil
	tmp := make([dynamic]Frame_Range, 0, len(ranges), allocator)
	defer delete(tmp)
	for r in ranges {
		s := clamp(r.start, 0, frame_count)
		e := clamp(r.end, 0, frame_count)
		if e > s do append(&tmp, Frame_Range{s, e})
	}
	if len(tmp) == 0 do return nil
	slice.sort_by(tmp[:], proc(a, b: Frame_Range) -> bool {
		if a.start != b.start do return a.start < b.start
		return a.end < b.end
	})
	out := make([dynamic]Frame_Range, 0, len(tmp), allocator)
	for r in tmp {
		if n := len(out); n > 0 && r.start <= out[n - 1].end {
			if r.end > out[n - 1].end do out[n - 1].end = r.end
		} else {
			append(&out, r)
		}
	}
	return out[:]
}

// A cut clip's new media: the concatenated AVI frames, the cut voice and game WAVs (nil
// when the input was empty), and the cut video's length.
Edit_Result :: struct {
	avi:      []u8,
	voice:    []u8,
	game:     []u8,
	duration: f64,
	frames:   int,
}

// `avi_data`'s frames selected by `ranges`, joined in order into a new AVI of the same
// size and frame rate; `voice_data` and `game_data` cut to the same spans (empty/nil
// input stays empty). False if the AVI isn't readable, no frame is selected, or a
// provided WAV isn't 16-bit PCM. All returned slices are allocated with `allocator`; the
// caller owns them and must delete those that are non-nil.
edit_clip_media :: proc(
	avi_data: []u8,
	voice_data, game_data: []u8,
	ranges: []Frame_Range,
	allocator := context.allocator,
) -> (result: Edit_Result, ok: bool) {
	info, parsed := parse_avi(avi_data, context.temp_allocator)
	if !parsed do return {}, false
	defer avi_info_destroy(&info, context.temp_allocator)
	norm := normalize_ranges(ranges, info.frame_count, context.temp_allocator)
	if len(norm) == 0 do return {}, false
	defer delete(norm, context.temp_allocator)

	frames := make([dynamic][]u8, 0, info.frame_count, context.temp_allocator)
	defer delete(frames)
	for r in norm {
		for i in r.start ..< r.end do append(&frames, info.frames[i])
	}
	fps := int(math.round(info.fps))
	if fps <= 0 do fps = 30
	avi := avi_encode(frames[:], info.width, info.height, fps, allocator)
	if avi == nil do return {}, false

	spans := make([]Time_Span, len(norm), context.temp_allocator)
	for r, i in norm {
		spans[i] = {f64(r.start) / f64(fps), f64(r.end) / f64(fps)}
	}
	original_duration := f64(info.frame_count) / f64(fps)
	duration := f64(len(frames)) / f64(fps)
	result = {avi = avi, duration = duration, frames = len(frames)}
	if len(voice_data) > 0 {
		out, wok := wav_cut_segments(voice_data, spans, original_duration, allocator)
		if !wok {
			delete(avi, allocator)
			return {}, false
		}
		result.voice = out
	}
	if len(game_data) > 0 {
		out, gok := wav_cut_segments(game_data, spans, original_duration, allocator)
		if !gok {
			delete(result.avi, allocator)
			if result.voice != nil do delete(result.voice, allocator)
			return {}, false
		}
		result.game = out
	}
	return result, true
}
