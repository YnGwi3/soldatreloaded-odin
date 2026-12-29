package client_test

// The clip's video: the preset choices (size, frame rate, JPEG quality and Off), the size
// a captured window becomes at each preset, the JPEG encoder, the MJPEG AVI writer's
// RIFF/chunk structure and sizes and its frame rate, the frame sampling that lines
// captured frames up on a clip's grid for a clip segment, Off turning capture off, and
// the video_start_ms an upload derives from the AVI's frame count and the demo's length.

import "core:encoding/endian"
import "core:os"
import "core:testing"

import "../../apps/client/match"
import "../../apps/client/menu"
import "../../apps/client/online"
import res "../../core/resources"

@(private = "file")
u16_at :: proc(data: []u8, at: int) -> u16 {
	v, _ := endian.get_u16(data[at:at + 2], .Little)
	return v
}

@(private = "file")
u32_at :: proc(data: []u8, at: int) -> u32 {
	v, _ := endian.get_u32(data[at:at + 4], .Little)
	return v
}

// A clip at `quality`'s preset, with frames captured at `ticks`, each labelled by its
// tick (the first byte of its data).
@(private = "file")
clip_video_frames_at :: proc(v: ^match.Clip_Video, quality: res.Clip_Video_Quality, ticks: []u32) {
	_, _ = match.clip_video_configure(v, quality)
	for tick in ticks {
		data := make([]u8, 4, context.allocator)
		data[0] = u8(tick)
		append(&v.frames, match.Clip_Video_Frame{tick = tick, data = data})
	}
}

@(test)
clip_video_presets_by_quality :: proc(t: ^testing.T) {
	high := match.clip_video_preset(.High)
	testing.expect(t, high.enabled, "High captures")
	testing.expect_value(t, high.max_width, 960)
	testing.expect_value(t, high.fps, 30)
	testing.expect_value(t, high.quality, 85)
	testing.expect_value(t, high.step, u32(2))

	medium := match.clip_video_preset(.Medium)
	testing.expect(t, medium.enabled, "Medium captures")
	testing.expect_value(t, medium.max_width, 720)
	testing.expect_value(t, medium.fps, 20)
	testing.expect_value(t, medium.quality, 82)
	testing.expect_value(t, medium.step, u32(3))

	low := match.clip_video_preset(.Low)
	testing.expect(t, low.enabled, "Low captures")
	testing.expect_value(t, low.max_width, 480)
	testing.expect_value(t, low.fps, 15)
	testing.expect_value(t, low.quality, 80)
	testing.expect_value(t, low.step, u32(4))

	very_high := match.clip_video_preset(.Very_High)
	testing.expect(t, very_high.enabled, "Very high captures")
	testing.expect_value(t, very_high.max_width, 1280)
	testing.expect_value(t, very_high.fps, 30)
	testing.expect_value(t, very_high.quality, 82)
	testing.expect_value(t, very_high.step, u32(2))

	ultra := match.clip_video_preset(.Ultra)
	testing.expect(t, ultra.enabled, "Ultra captures")
	testing.expect_value(t, ultra.max_width, 1920)
	testing.expect_value(t, ultra.fps, 30)
	testing.expect_value(t, ultra.quality, 80)
	testing.expect_value(t, ultra.step, u32(2))

	off := match.clip_video_preset(.Off)
	testing.expect(t, !off.enabled, "Off captures nothing")
	testing.expect_value(t, off.max_width, 0)
	testing.expect_value(t, off.fps, 0)
	testing.expect_value(t, off.quality, 0)
	testing.expect_value(t, off.step, u32(0))

	// each fps divides TICK_RATE 60, and the step is the ticks between two frames
	for quality in ([?]res.Clip_Video_Quality{.Low, .Medium, .High, .Very_High, .Ultra}) {
		p := match.clip_video_preset(quality)
		testing.expect_value(t, p.step, u32(60 / p.fps))
		testing.expect_value(t, p.fps * int(p.step), 60)
	}

	// a value that isn't a choice reads as High
	outside := match.clip_video_preset(res.Clip_Video_Quality(99))
	testing.expect_value(t, outside.max_width, 960)
	testing.expect_value(t, outside.fps, 30)
}

@(test)
clip_video_configure_takes_the_preset_and_resets_on_change :: proc(t: ^testing.T) {
	v: match.Clip_Video
	defer {
		for f in v.frames do delete(f.data)
		delete(v.frames)
	}
	changed, enabled := match.clip_video_configure(&v, .High)
	testing.expect(t, changed && enabled, "the first choice is set")
	testing.expect(t, v.max_width == 960 && v.fps == 30 && v.quality == 85 && v.step == 2, "High's values are on the clip")

	// a frame already kept: the same choice keeps it, a different one lets it go
	data := make([]u8, 2, context.allocator)
	data[0] = 1
	append(&v.frames, match.Clip_Video_Frame{tick = 10, data = data})
	v.bytes = len(data)
	v.armed = true
	changed, enabled = match.clip_video_configure(&v, .High)
	testing.expect(t, !changed && enabled, "the same choice changes nothing")
	testing.expect_value(t, len(v.frames), 1)

	changed, enabled = match.clip_video_configure(&v, .Low)
	testing.expect(t, changed && enabled, "Low is a different choice")
	testing.expect(t, v.max_width == 480 && v.fps == 15 && v.quality == 80 && v.step == 4, "Low's values are on the clip")
	testing.expect_value(t, len(v.frames), 0)
	testing.expect_value(t, v.bytes, 0)
	testing.expect(t, !v.armed, "the rolling video starts over")

	changed, enabled = match.clip_video_configure(&v, .Ultra)
	testing.expect(t, changed && enabled, "Ultra is a different choice")
	testing.expect(t, v.max_width == 1920 && v.fps == 30 && v.quality == 80 && v.step == 2, "Ultra's values are on the clip")

	changed, enabled = match.clip_video_configure(&v, .Very_High)
	testing.expect(t, changed && enabled, "Very high is a different choice")
	testing.expect(t, v.max_width == 1280 && v.fps == 30 && v.quality == 82 && v.step == 2, "Very high's values are on the clip")

	// Off is a change too: every frame is let go and no preset is left on the clip
	append(&v.frames, match.Clip_Video_Frame{tick = 12, data = make([]u8, 2, context.allocator)})
	v.bytes = 2
	changed, enabled = match.clip_video_configure(&v, .Off)
	testing.expect(t, changed && !enabled, "Off turns it off")
	testing.expect_value(t, len(v.frames), 0)
	testing.expect(t, v.max_width == 0 && v.fps == 0 && v.quality == 0 && v.step == 0, "no preset on the clip")
	changed, enabled = match.clip_video_configure(&v, .Off)
	testing.expect(t, !changed && !enabled, "Off again changes nothing")
}

@(test)
clip_video_dims_fit_the_preset :: proc(t: ^testing.T) {
	high := match.clip_video_preset(.High).max_width
	medium := match.clip_video_preset(.Medium).max_width
	low := match.clip_video_preset(.Low).max_width
	very_high := match.clip_video_preset(.Very_High).max_width
	ultra := match.clip_video_preset(.Ultra).max_width
	testing.expect_value(t, high, 960)
	testing.expect_value(t, medium, 720)
	testing.expect_value(t, low, 480)
	testing.expect_value(t, very_high, 1280)
	testing.expect_value(t, ultra, 1920)

	// High: at most 960 wide
	w, h := match.clip_video_dims(1920, 1080, high)
	testing.expect_value(t, w, 960)
	testing.expect_value(t, h, 540)
	w, h = match.clip_video_dims(1280, 720, high)
	testing.expect_value(t, w, 960)
	testing.expect_value(t, h, 540)
	w, h = match.clip_video_dims(640, 480, high)
	testing.expect_value(t, w, 640)
	testing.expect_value(t, h, 480)
	w, h = match.clip_video_dims(800, 601, high) // odd height rounded, made even
	testing.expect_value(t, w, 800)
	testing.expect_value(t, h, 600)
	w, h = match.clip_video_dims(101, 51, high) // odd sides: even, aspect kept
	testing.expect_value(t, w, 100)
	testing.expect_value(t, h, 50)
	w, h = match.clip_video_dims(50, 30, high) // narrower than 960: unchanged
	testing.expect_value(t, w, 50)
	testing.expect_value(t, h, 30)
	w, h = match.clip_video_dims(1000, 1000, high)
	testing.expect_value(t, w, 960)
	testing.expect_value(t, h, 960)
	w, h = match.clip_video_dims(3, 3, high)
	testing.expect_value(t, w, 2)
	testing.expect_value(t, h, 2)
	w, h = match.clip_video_dims(0, 0, high)
	testing.expect_value(t, w, 0)
	testing.expect_value(t, h, 0)

	// Medium: at most 720 wide
	w, h = match.clip_video_dims(1920, 1080, medium)
	testing.expect_value(t, w, 720)
	testing.expect_value(t, h, 404)
	w, h = match.clip_video_dims(1280, 720, medium)
	testing.expect_value(t, w, 720)
	testing.expect_value(t, h, 404)
	w, h = match.clip_video_dims(640, 480, medium) // narrower than 720: unchanged
	testing.expect_value(t, w, 640)
	testing.expect_value(t, h, 480)
	w, h = match.clip_video_dims(1000, 1000, medium)
	testing.expect_value(t, w, 720)
	testing.expect_value(t, h, 720)

	// Low: at most 480 wide
	w, h = match.clip_video_dims(1920, 1080, low)
	testing.expect_value(t, w, 480)
	testing.expect_value(t, h, 270)
	w, h = match.clip_video_dims(1280, 720, low)
	testing.expect_value(t, w, 480)
	testing.expect_value(t, h, 270)
	w, h = match.clip_video_dims(640, 480, low)
	testing.expect_value(t, w, 480)
	testing.expect_value(t, h, 360)
	w, h = match.clip_video_dims(800, 601, low)
	testing.expect_value(t, w, 480)
	testing.expect_value(t, h, 360)
	w, h = match.clip_video_dims(50, 30, low) // narrower than 480: unchanged
	testing.expect_value(t, w, 50)
	testing.expect_value(t, h, 30)

	// Very high: at most 1280 wide (720p at 16:9)
	w, h = match.clip_video_dims(1920, 1080, very_high)
	testing.expect_value(t, w, 1280)
	testing.expect_value(t, h, 720)
	w, h = match.clip_video_dims(3840, 2160, very_high)
	testing.expect_value(t, w, 1280)
	testing.expect_value(t, h, 720)
	w, h = match.clip_video_dims(1000, 1000, very_high) // narrower than 1280: unchanged
	testing.expect_value(t, w, 1000)
	testing.expect_value(t, h, 1000)

	// Ultra: at most 1920 wide (1080p at 16:9)
	w, h = match.clip_video_dims(1920, 1080, ultra)
	testing.expect_value(t, w, 1920)
	testing.expect_value(t, h, 1080)
	w, h = match.clip_video_dims(3840, 2160, ultra)
	testing.expect_value(t, w, 1920)
	testing.expect_value(t, h, 1080)
	w, h = match.clip_video_dims(2560, 1440, ultra)
	testing.expect_value(t, w, 1920)
	testing.expect_value(t, h, 1080)
	w, h = match.clip_video_dims(1280, 720, ultra) // narrower than 1920: unchanged
	testing.expect_value(t, w, 1280)
	testing.expect_value(t, h, 720)

	// an odd width is made even; no width (Off) has no size
	w, h = match.clip_video_dims(1920, 1080, 721)
	testing.expect_value(t, w, 720)
	testing.expect_value(t, h, 404)
	w, h = match.clip_video_dims(1920, 1080, 0)
	testing.expect_value(t, w, 0)
	testing.expect_value(t, h, 0)
}

@(test)
clip_video_resize_downscales_fast_and_keeps_rows :: proc(t: ^testing.T) {
	// 4x4 -> 2x2 is one 2x2 box halving: each output pixel is its block's average.
	// R: 10 10 30 30 / 10 10 30 30 / 50 50 70 70 / 50 50 70 70
	src := make([]u8, 4 * 4 * 4, context.allocator)
	defer delete(src)
	quadrant := [4]u8{10, 30, 50, 70}
	for y in 0 ..< 4 {
		for x in 0 ..< 4 {
			i := (y * 4 + x) * 4
			src[i] = quadrant[(y / 2) * 2 + x / 2]
			src[i + 1] = 40 + u8(y)
			src[i + 2] = 90 + u8(x)
			src[i + 3] = 255
		}
	}
	out := match.clip_resize_rgba(src, 4, 4, 2, 2, context.allocator)
	defer delete(out)
	testing.expect_value(t, len(out), 2 * 2 * 4)
	want_r := [4]u8{10, 30, 50, 70}
	for y in 0 ..< 2 {
		for x in 0 ..< 2 {
			i := (y * 2 + x) * 4
			testing.expect_value(t, out[i], want_r[y * 2 + x]) // top-left, top-right, bottom-left, bottom-right
			testing.expect_value(t, out[i + 3], u8(255))
		}
	}

	// 8x8 -> 2x2 takes two box halvings, still averaging each 4x4 block; rows stay top-down.
	big := make([]u8, 8 * 8 * 4, context.allocator)
	defer delete(big)
	for y in 0 ..< 8 {
		for x in 0 ..< 8 {
			i := (y * 8 + x) * 4
			if y < 4 {
				big[i] = 200 if x < 4 else 40 // top-left red-ish, top-right green-ish
				big[i + 1] = 40 if x < 4 else 200
			} else {
				big[i] = 20 if x < 4 else 240 // bottom-left dark, bottom-right bright
				big[i + 1] = 60
			}
			big[i + 2] = 80
			big[i + 3] = 255
		}
	}
	small := match.clip_resize_rgba(big, 8, 8, 2, 2, context.allocator)
	defer delete(small)
	testing.expect_value(t, len(small), 2 * 2 * 4)
	testing.expect(t, small[0] == 200 && small[1] == 40, "top-left block keeps its colour")
	testing.expect(t, small[4] == 40 && small[5] == 200, "top-right block keeps its colour")
	testing.expect(t, small[8] == 20 && small[9] == 60, "bottom-left block is on the second row")
	testing.expect(t, small[12] == 240 && small[13] == 60, "bottom-right block is on the second row")

	// A fractional reduction (6x6 -> 4x4) uses the bilinear path: top half red, bottom half
	// blue must stay that way with the first row at the top.
	mixed := make([]u8, 6 * 6 * 4, context.allocator)
	defer delete(mixed)
	for y in 0 ..< 6 {
		for x in 0 ..< 6 {
			i := (y * 6 + x) * 4
			if y < 3 {
				mixed[i] = 240
				mixed[i + 2] = 20
			} else {
				mixed[i] = 20
				mixed[i + 2] = 240
			}
			mixed[i + 3] = 255
		}
	}
	frac := match.clip_resize_rgba(mixed, 6, 6, 4, 4, context.allocator)
	defer delete(frac)
	testing.expect_value(t, len(frac), 4 * 4 * 4)
	testing.expect(t, frac[0] > 200 && frac[2] < 60, "the first output row comes from the red top")
	testing.expect(t, frac[(3 * 4) * 4] < 60 && frac[(3 * 4) * 4 + 2] > 200, "the last output row comes from the blue bottom")

	// Same size is a copy; bad inputs return nil.
	same := match.clip_resize_rgba(src, 4, 4, 4, 4, context.allocator)
	defer delete(same)
	testing.expect_value(t, len(same), len(src))
	for b, i in src do testing.expect_value(t, same[i], b)
	testing.expect(t, match.clip_resize_rgba(src[:10], 4, 4, 2, 2) == nil, "a short source is refused")
	testing.expect(t, match.clip_resize_rgba(src, 0, 4, 2, 2) == nil, "a zero source width is refused")
	testing.expect(t, match.clip_resize_rgba(src, 4, 4, 0, 2) == nil, "a zero target width is refused")
}

@(test)
clip_video_off_keeps_clips_without_capture :: proc(t: ^testing.T) {
	config := res.DEFAULT_CLIENT_CONFIG
	config.demos.clip_seconds = 15
	config.demos.clip_video_quality = .High
	line: online.Line
	line.state = .Joined
	line.round = 7
	m := new(match.Match) // the match is too big for the stack
	defer free(m)
	m.mode = .Online
	m.config = &config
	m.line = &line
	m.clips.round = 7

	testing.expect(t, match.clip_video_on(m), "High captures online in a round")
	testing.expect(t, match.clip_video_quality_on(m), "and the choice is on")
	config.demos.clip_video_quality = .Medium
	testing.expect(t, match.clip_video_on(m), "Medium captures too")
	config.demos.clip_video_quality = .Low
	testing.expect(t, match.clip_video_on(m), "and Low")
	config.demos.clip_video_quality = .Very_High
	testing.expect(t, match.clip_video_on(m), "Very high captures too")
	config.demos.clip_video_quality = .Ultra
	testing.expect(t, match.clip_video_on(m), "and Ultra")
	config.demos.clip_video_quality = .Off
	testing.expect(t, !match.clip_video_on(m), "Off captures nothing")
	testing.expect(t, !match.clip_video_quality_on(m), "the quality is Off")
	testing.expect(t, match.clips_voice_on(m), "Off still keeps the clip's voice timeline")

	config.demos.clip_video_quality = .High
	config.demos.clip_seconds = 0
	testing.expect(t, !match.clip_video_on(m), "no clip length, no capture")
	config.demos.clip_seconds = 15
	m.mode = .Offline
	testing.expect(t, !match.clip_video_on(m), "offline never captures")
	m.mode = .Online
	m.line = nil
	testing.expect(t, !match.clip_video_on(m), "no line, no capture")
}

@(test)
clip_video_jpeg_encodes_rgba :: proc(t: ^testing.T) {
	W, H :: 64, 48
	rgba := make([]u8, W * H * 4, context.allocator)
	defer delete(rgba)
	for y in 0 ..< H {
		for x in 0 ..< W {
			i := (y * W + x) * 4
			rgba[i] = u8(x * 4)
			rgba[i + 1] = u8(y * 5)
			rgba[i + 2] = u8((x + y) * 2)
			rgba[i + 3] = 255
		}
	}
	jpeg := match.clip_jpeg_encode_rgba(raw_data(rgba), W, H, 80, context.allocator)
	defer delete(jpeg)
	testing.expect(t, len(jpeg) > 100, "a real JPEG comes out")
	testing.expect_value(t, jpeg[0], u8(0xFF))
	testing.expect_value(t, jpeg[1], u8(0xD8)) // SOI
	testing.expect_value(t, jpeg[len(jpeg) - 2], u8(0xFF))
	testing.expect_value(t, jpeg[len(jpeg) - 1], u8(0xD9)) // EOI
	// no pixels, no image
	testing.expect_value(t, len(match.clip_jpeg_encode_rgba(nil, 10, 10)), 0)
}

@(test)
clip_video_avi_has_riff_hdrl_and_movi :: proc(t: ^testing.T) {
	// frames of odd and even lengths, to exercise chunk padding
	f0 := []u8{0xFF, 0xD8, 0x11}
	f1 := []u8{0xFF, 0xD8, 0x22, 0x33}
	f2 := []u8{0xFF, 0xD8, 0x44, 0x55, 0x66}
	frames := [][]u8{f0, f1, f2}
	W, H :: 480, 270
	fps := match.clip_video_preset(.High).fps
	avi := match.clip_avi_encode(frames, W, H, fps, context.allocator)
	defer delete(avi)
	testing.expect_value(t, len(avi), match.clip_avi_size(frames))

	// RIFF AVI
	testing.expect_value(t, string(avi[0:4]), "RIFF")
	testing.expect_value(t, u32_at(avi, 4), u32(len(avi) - 8))
	testing.expect_value(t, string(avi[8:12]), "AVI ")

	// LIST hdrl
	testing.expect_value(t, string(avi[12:16]), "LIST")
	testing.expect_value(t, u32_at(avi, 16), u32(match.CLIP_AVI_HDRL_BYTES))
	testing.expect_value(t, string(avi[20:24]), "hdrl")
	// avih
	testing.expect_value(t, string(avi[24:28]), "avih")
	testing.expect_value(t, u32_at(avi, 28), u32(56))
	testing.expect_value(t, u32_at(avi, 32), u32(1_000_000 / fps))
	testing.expect_value(t, u32_at(avi, 48), u32(len(frames))) // dwTotalFrames
	testing.expect_value(t, u32_at(avi, 56), u32(1)) // dwStreams
	testing.expect_value(t, u32_at(avi, 64), u32(W)) // dwWidth
	testing.expect_value(t, u32_at(avi, 68), u32(H)) // dwHeight
	// LIST strl
	testing.expect_value(t, string(avi[88:92]), "LIST")
	testing.expect_value(t, u32_at(avi, 92), u32(4 + (8 + 56) + (8 + 40)))
	testing.expect_value(t, string(avi[96:100]), "strl")
	// strh: vids/MJPG, scale 1, rate high's fps, length 3
	testing.expect_value(t, string(avi[100:104]), "strh")
	testing.expect_value(t, u32_at(avi, 104), u32(56))
	testing.expect_value(t, string(avi[108:112]), "vids")
	testing.expect_value(t, string(avi[112:116]), "MJPG")
	testing.expect_value(t, u32_at(avi, 128), u32(1)) // dwScale
	testing.expect_value(t, u32_at(avi, 132), u32(fps)) // dwRate
	testing.expect_value(t, u32_at(avi, 140), u32(len(frames))) // dwLength
	testing.expect_value(t, u16_at(avi, 160), u16(W)) // rcFrame.right
	testing.expect_value(t, u16_at(avi, 162), u16(H)) // rcFrame.bottom
	// strf: 24-bit MJPG BITMAPINFOHEADER
	testing.expect_value(t, string(avi[164:168]), "strf")
	testing.expect_value(t, u32_at(avi, 168), u32(40))
	testing.expect_value(t, u32_at(avi, 172), u32(40)) // biSize
	testing.expect_value(t, u32_at(avi, 176), u32(W))
	testing.expect_value(t, u32_at(avi, 180), u32(H))
	testing.expect_value(t, u16_at(avi, 186), u16(24)) // biBitCount
	testing.expect_value(t, string(avi[188:192]), "MJPG")

	// LIST movi: each frame a padded 00dc chunk, in order
	testing.expect_value(t, string(avi[212:216]), "LIST")
	movi_size := int(u32_at(avi, 216))
	testing.expect_value(t, string(avi[220:224]), "movi")
	at := 224
	for frame in frames {
		testing.expect_value(t, string(avi[at:at + 4]), "00dc")
		n := int(u32_at(avi, at + 4))
		testing.expect_value(t, n, len(frame))
		at += 8
		for b, j in frame do testing.expect_value(t, avi[at + j], b)
		at += n
		if n & 1 != 0 {
			testing.expect_value(t, avi[at], u8(0)) // padded to an even length
			at += 1
		}
	}
	testing.expect_value(t, at, len(avi))
	testing.expect_value(t, at - 224 + 4, movi_size) // "movi" + the chunks

	// the upload reads the frame count and rate back out of the stream header
	n, rate, scale, info_ok := menu.clips_avi_info(avi)
	testing.expect(t, info_ok, "the AVI header is read back")
	testing.expect_value(t, n, len(frames))
	testing.expect_value(t, rate, fps)
	testing.expect_value(t, scale, 1)

	// each preset's frame rate is written into the main header and the stream header
	for quality in ([?]res.Clip_Video_Quality{.Low, .Medium, .High, .Very_High, .Ultra}) {
		p := match.clip_video_preset(quality)
		encoded := match.clip_avi_encode(frames, W, H, p.fps, context.allocator)
		defer delete(encoded)
		testing.expect_value(t, u32_at(encoded, 32), u32(1_000_000 / p.fps)) // dwMicroSecPerFrame
		testing.expect_value(t, u32_at(encoded, 132), u32(p.fps)) // dwRate: rate / scale frames a second
		en, erate, escale, eok := menu.clips_avi_info(encoded)
		testing.expect(t, eok, "the preset's AVI header reads back")
		testing.expect_value(t, en, len(frames))
		testing.expect_value(t, erate, p.fps)
		testing.expect_value(t, escale, 1)
	}
}

@(test)
clip_video_sampling_on_the_clip_grid :: proc(t: ^testing.T) {
	// frames captured at these ticks; the grid's slots land every step ticks
	ticks := []u32{10, 14, 18, 22, 26, 30, 34, 42, 46, 50}

	// High: a frame every 2 ticks (30 fps)
	high: match.Clip_Video
	defer {
		for f in high.frames do delete(f.data)
		delete(high.frames)
	}
	clip_video_frames_at(&high, .High, ticks)
	// a 40-tick segment ending at 50: window 24 -> last 24 ticks, 12 slots from 26
	frames, start, ok := match.clip_video_pick(&high, 50, 40, 24, context.allocator)
	defer delete(frames)
	testing.expect(t, ok, "the window is covered")
	testing.expect_value(t, start, u32(26)) // >= the segment's begin (10)
	testing.expect_value(t, len(frames), 12)
	// each slot takes the latest frame at or before it; skipped frames repeat the one before
	got := []u8{26, 26, 30, 30, 34, 34, 34, 42, 42, 42, 46, 46}
	for tick, i in got do testing.expect_value(t, frames[i][0], tick)

	// a segment shorter than the window: start moves to the segment's begin, never before
	short, short_start, short_ok := match.clip_video_pick(&high, 20, 10, 24, context.allocator)
	defer delete(short)
	testing.expect(t, short_ok)
	testing.expect_value(t, short_start, u32(10)) // 20 - 5 * 2; the segment began at 10
	testing.expect_value(t, len(short), 5)
	got_short := []u8{10, 10, 14, 14, 18}
	for tick, i in got_short do testing.expect_value(t, short[i][0], tick)
	// a segment whose ticks land on the grid exactly:
	exact, exact_start, exact_ok := match.clip_video_pick(&high, 22, 12, 24, context.allocator)
	defer delete(exact)
	testing.expect(t, exact_ok)
	testing.expect_value(t, exact_start, u32(10)) // 22 - 6 * 2 = 10 = the segment's begin
	testing.expect_value(t, len(exact), 6)
	got_exact := []u8{10, 10, 14, 14, 18, 18}
	for tick, i in got_exact do testing.expect_value(t, exact[i][0], tick)

	// Medium: a frame every 3 ticks (20 fps)
	medium: match.Clip_Video
	defer {
		for f in medium.frames do delete(f.data)
		delete(medium.frames)
	}
	clip_video_frames_at(&medium, .Medium, ticks)
	mframes, mstart, mok := match.clip_video_pick(&medium, 50, 40, 24, context.allocator)
	defer delete(mframes)
	testing.expect(t, mok, "Medium's window is covered")
	testing.expect_value(t, mstart, u32(26))
	testing.expect_value(t, len(mframes), 8)
	mgot := []u8{26, 30, 30, 34, 34, 42, 42, 46}
	for tick, i in mgot do testing.expect_value(t, mframes[i][0], tick)

	// Low: a frame every 4 ticks (15 fps)
	low: match.Clip_Video
	defer {
		for f in low.frames do delete(f.data)
		delete(low.frames)
	}
	clip_video_frames_at(&low, .Low, ticks)
	lframes, lstart, lok := match.clip_video_pick(&low, 50, 40, 24, context.allocator)
	defer delete(lframes)
	testing.expect(t, lok, "Low's window is covered")
	testing.expect_value(t, lstart, u32(26))
	testing.expect_value(t, len(lframes), 6)
	lgot := []u8{26, 30, 34, 34, 42, 46}
	for tick, i in lgot do testing.expect_value(t, lframes[i][0], tick)
	// a segment shorter than the window: its slots on Low's grid, from the segment's begin
	low_short, low_short_start, low_short_ok := match.clip_video_pick(&low, 20, 10, 24, context.allocator)
	defer delete(low_short)
	testing.expect(t, low_short_ok)
	testing.expect_value(t, low_short_start, u32(12))
	testing.expect_value(t, len(low_short), 2)
	low_got := []u8{10, 14}
	for tick, i in low_got do testing.expect_value(t, low_short[i][0], tick)

	// no frame in the segment at all: nothing to write
	empty: match.Clip_Video
	defer delete(empty.frames)
	_, _ = match.clip_video_configure(&empty, .High)
	none, _, none_ok := match.clip_video_pick(&empty, 50, 40, 24, context.allocator)
	defer delete(none)
	testing.expect(t, !none_ok)

	// frames kept with no preset set (step 0, as when Off): nothing to pick
	no_step: match.Clip_Video
	defer {
		for f in no_step.frames do delete(f.data)
		delete(no_step.frames)
	}
	append(&no_step.frames, match.Clip_Video_Frame{tick = 10, data = make([]u8, 2, context.allocator)})
	_, _, no_step_ok := match.clip_video_pick(&no_step, 12, 4, 4, context.allocator)
	testing.expect(t, !no_step_ok, "a clip with no step set picks no frames")
}

@(test)
clip_video_trim_keeps_the_window :: proc(t: ^testing.T) {
	c: match.Clips
	defer {
		for f in c.video.frames do delete(f.data)
		delete(c.video.frames)
	}
	for tick in ([?]u32{10, 14, 18, 22, 26}) {
		data := make([]u8, 2)
		data[0] = u8(tick)
		append(&c.video.frames, match.Clip_Video_Frame{tick = tick, data = data})
		c.video.bytes += len(data)
	}
	match.clip_video_trim(&c, 18)
	testing.expect_value(t, len(c.video.frames), 3)
	testing.expect_value(t, c.video.frames[0].tick, u32(18))
	testing.expect_value(t, c.video.frames[2].tick, u32(26))
	testing.expect_value(t, c.video.bytes, 6)
}

@(test)
clip_video_start_ms_follows_the_demo_length :: proc(t: ^testing.T) {
	// a 15 s clip: 450 frames at 30 fps = 900 ticks = the demo's whole length -> offset 0
	testing.expect_value(t, menu.clips_video_start_ms(900, 450, 30, 1), i32(0))
	// a 120 s clip with the last 30 s of video: 900 frames = 1800 ticks; 5400 ticks from the start
	testing.expect_value(t, menu.clips_video_start_ms(7200, 900, 30, 1), i32(90000))
	// a 120 s clip with only the last 10 s of video: 300 frames
	testing.expect_value(t, menu.clips_video_start_ms(7200, 300, 30, 1), i32(110000))
	// a segment whose ticks don't divide by the frame step: the remainder is the offset
	testing.expect_value(t, menu.clips_video_start_ms(10, 2, 30, 1), i32(100)) // 2 frames = 4 ticks; 6 ticks left
	// a 15 fps AVI uses the same rule (2 frames = 8 ticks; 2 ticks left)
	testing.expect_value(t, menu.clips_video_start_ms(10, 2, 15, 1), i32(33))
	// and a 20 fps one (2 frames = 6 ticks; 4 ticks left)
	testing.expect_value(t, menu.clips_video_start_ms(10, 2, 20, 1), i32(66))
	// a clip shorter than its video: no negative offset
	testing.expect_value(t, menu.clips_video_start_ms(2, 1, 30, 1), i32(0))
	// past the platform's range it holds at 120000
	testing.expect_value(t, menu.clips_video_start_ms(9000, 1, 30, 1), i32(120000))
}

@(test)
clip_write_video_writes_the_segment_avi :: proc(t: ^testing.T) {
	PATH :: "test_clip_video/clip.avi"
	defer os.remove_all("test_clip_video")
	c: match.Clips
	defer {
		for f in c.video.frames do delete(f.data)
		delete(c.video.frames)
	}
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
	// High: a frame every 2 ticks, 30 fps
	_, _ = match.clip_video_configure(&c.video, .High)
	c.video.width, c.video.height = W, H
	for tick in ([?]u32{100, 104, 108}) {
		jpeg := match.clip_jpeg_encode_rgba(raw_data(rgba), W, H, 80, context.allocator)
		testing.expect(t, len(jpeg) > 100, "a JPEG is captured")
		append(&c.video.frames, match.Clip_Video_Frame{tick = tick, data = jpeg})
		c.video.bytes += len(jpeg)
	}
	// the 12-tick segment begun at 100: six frames on the 30 fps grid
	frames, ok := match.clip_write_video(&c, PATH, 100, 12, 12)
	testing.expect(t, ok, "the video is written")
	testing.expect_value(t, frames, 6)
	data, err := os.read_entire_file(PATH, context.allocator)
	testing.expect(t, err == nil, "the AVI is readable back")
	defer delete(data)
	testing.expect(t, len(data) > 224, "a whole AVI")
	n, rate, scale, info_ok := menu.clips_avi_info(data)
	testing.expect(t, info_ok, "its stream header reads back")
	testing.expect_value(t, n, 6)
	testing.expect_value(t, rate, match.clip_video_preset(.High).fps)
	testing.expect_value(t, scale, 1)
	testing.expect_value(t, menu.clips_video_start_ms(12, n, rate, scale), i32(0)) // video covers the whole segment

	// Low: the same 12-tick segment at 15 fps (4 ticks a frame) is three frames, in an AVI
	// whose headers say 15 fps
	low := match.clip_video_preset(.Low)
	c.video.max_width, c.video.fps, c.video.quality, c.video.step = low.max_width, low.fps, low.quality, low.step
	frames_low, ok_low := match.clip_write_video(&c, PATH, 100, 12, 12)
	testing.expect(t, ok_low, "the Low preset's video is written")
	testing.expect_value(t, frames_low, 3)
	data_low, err_low := os.read_entire_file(PATH, context.allocator)
	testing.expect(t, err_low == nil, "the Low AVI is readable back")
	defer delete(data_low)
	nl, rate_low, scale_low, info_low := menu.clips_avi_info(data_low)
	testing.expect(t, info_low, "its stream header reads back")
	testing.expect_value(t, nl, 3)
	testing.expect_value(t, rate_low, low.fps)
	testing.expect_value(t, scale_low, 1)
	testing.expect_value(t, menu.clips_video_start_ms(12, nl, rate_low, scale_low), i32(0))

	// back to High for a segment twice as long as its window: the video is the last
	// window and starts later
	high := match.clip_video_preset(.High)
	c.video.max_width, c.video.fps, c.video.quality, c.video.step = high.max_width, high.fps, high.quality, high.step
	c.video.frames[0].tick = 124 // move the frames to a later window: 124, 128, 132
	c.video.frames[1].tick = 128
	c.video.frames[2].tick = 132
	frames2, ok2 := match.clip_write_video(&c, PATH, 100, 40, 12)
	testing.expect(t, ok2, "the later window is written")
	testing.expect_value(t, frames2, 6)
	data2, err2 := os.read_entire_file(PATH, context.allocator)
	testing.expect(t, err2 == nil)
	defer delete(data2)
	n2, rate2, scale2, info2 := menu.clips_avi_info(data2)
	testing.expect(t, info2)
	// 40-tick demo, 3 frames = 12 ticks of video: it starts 28 ticks (467 ms) in
	testing.expect_value(t, menu.clips_video_start_ms(40, n2, rate2, scale2), i32(466))
}

@(test)
clip_video_off_writes_no_video :: proc(t: ^testing.T) {
	PATH :: "test_clip_video/off.avi"
	defer os.remove_all("test_clip_video")
	c: match.Clips
	defer {
		for f in c.video.frames do delete(f.data)
		delete(c.video.frames)
	}
	// the choice turned Off: no preset is left on the clip and no video is written, even
	// with a frame from before
	_, _ = match.clip_video_configure(&c.video, .High)
	c.video.width, c.video.height = 64, 48
	append(&c.video.frames, match.Clip_Video_Frame{tick = 10, data = make([]u8, 4, context.allocator)})
	_, _ = match.clip_video_configure(&c.video, .Off)
	testing.expect_value(t, len(c.video.frames), 0)
	append(&c.video.frames, match.Clip_Video_Frame{tick = 10, data = make([]u8, 4, context.allocator)})
	_, ok := match.clip_write_video(&c, PATH, 0, 12, 12)
	testing.expect(t, !ok, "Off writes no video")
	testing.expect(t, !os.exists(PATH), "and writes no file")
}

@(test)
clip_render_preset_turns_old_off_into_medium :: proc(t: ^testing.T) {
	medium := match.clip_video_preset(.Medium)
	off := match.clip_render_preset(.Off)
	testing.expect_value(t, off.max_width, medium.max_width)
	testing.expect_value(t, off.fps, medium.fps)
	testing.expect_value(t, off.video_kbps, medium.video_kbps)
	testing.expect(t, off.enabled, "rendering from an old Off still has a preset")
	testing.expect_value(t, match.clip_render_preset(.Ultra).max_width, 1920)
	testing.expect(t, medium.video_kbps > 0 && match.clip_video_preset(.Ultra).video_kbps > medium.video_kbps, "higher presets have higher MP4 rate targets")
}

// The export/render and upload limits allow a full 30 s Ultra clip: the source AVI cap
// is above 100 MiB, matching the in-game player, and the JSON request cap leaves room for
// the AVI, MP4 and audio in one base64-encoded upload.
@(test)
clip_size_limits_cover_full_ultra_clip :: proc(t: ^testing.T) {
	testing.expect_value(t, match.CLIP_VIDEO_MAX_BYTES, 128 << 20)
	testing.expect(t, match.CLIP_VIDEO_MAX_BYTES > 100 << 20, "the rendered AVI cap is over 100 MiB")
	testing.expect_value(t, match.CLIP_REQUEST_MAX_BYTES, 256 << 20)
	testing.expect_value(t, menu.CLIPS_VIDEO_MAX_BYTES, 128 << 20)
	testing.expect_value(t, menu.CLIPS_REQUEST_MAX_BYTES, 256 << 20)
	testing.expect_value(t, menu.CLIPS_MP4_MAX_BYTES, 32 << 20)
}
