package client_test

// The clip's video: the size a captured window becomes, the JPEG encoder, the MJPEG AVI
// writer's RIFF/chunk structure and sizes, the frame sampling that lines captured frames
// up on the 30 fps grid for a clip segment, and the video_start_ms an upload derives
// from the AVI's frame count and the demo's length.

import "core:encoding/endian"
import "core:os"
import "core:testing"

import "../../apps/client/match"
import "../../apps/client/menu"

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

@(test)
clip_video_dims_fits_960_even :: proc(t: ^testing.T) {
	w, h := match.clip_video_dims(1920, 1080)
	testing.expect_value(t, w, 960)
	testing.expect_value(t, h, 540)
	w, h = match.clip_video_dims(1280, 720)
	testing.expect_value(t, w, 960)
	testing.expect_value(t, h, 540)
	w, h = match.clip_video_dims(640, 480)
	testing.expect_value(t, w, 640)
	testing.expect_value(t, h, 480)
	w, h = match.clip_video_dims(800, 601) // odd height rounded, made even
	testing.expect_value(t, w, 800)
	testing.expect_value(t, h, 600)
	w, h = match.clip_video_dims(101, 51) // odd sides: even, aspect kept
	testing.expect_value(t, w, 100)
	testing.expect_value(t, h, 50)
	w, h = match.clip_video_dims(50, 30) // narrower than 960: unchanged
	testing.expect_value(t, w, 50)
	testing.expect_value(t, h, 30)
	w, h = match.clip_video_dims(1000, 1000)
	testing.expect_value(t, w, 960)
	testing.expect_value(t, h, 960)
	w, h = match.clip_video_dims(3, 3)
	testing.expect_value(t, w, 2)
	testing.expect_value(t, h, 2)
	w, h = match.clip_video_dims(0, 0)
	testing.expect_value(t, w, 0)
	testing.expect_value(t, h, 0)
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
	avi := match.clip_avi_encode(frames, W, H, match.CLIP_VIDEO_FPS, context.allocator)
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
	testing.expect_value(t, u32_at(avi, 32), u32(1_000_000 / match.CLIP_VIDEO_FPS))
	testing.expect_value(t, u32_at(avi, 48), u32(len(frames))) // dwTotalFrames
	testing.expect_value(t, u32_at(avi, 56), u32(1)) // dwStreams
	testing.expect_value(t, u32_at(avi, 64), u32(W)) // dwWidth
	testing.expect_value(t, u32_at(avi, 68), u32(H)) // dwHeight
	// LIST strl
	testing.expect_value(t, string(avi[88:92]), "LIST")
	testing.expect_value(t, u32_at(avi, 92), u32(4 + (8 + 56) + (8 + 40)))
	testing.expect_value(t, string(avi[96:100]), "strl")
	// strh: vids/MJPG, scale 1, rate 30, length 3
	testing.expect_value(t, string(avi[100:104]), "strh")
	testing.expect_value(t, u32_at(avi, 104), u32(56))
	testing.expect_value(t, string(avi[108:112]), "vids")
	testing.expect_value(t, string(avi[112:116]), "MJPG")
	testing.expect_value(t, u32_at(avi, 128), u32(1)) // dwScale
	testing.expect_value(t, u32_at(avi, 132), u32(match.CLIP_VIDEO_FPS)) // dwRate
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
	testing.expect_value(t, rate, match.CLIP_VIDEO_FPS)
	testing.expect_value(t, scale, 1)
}

@(test)
clip_video_sampling_on_the_30fps_grid :: proc(t: ^testing.T) {
	v: match.Clip_Video
	defer {
		for f in v.frames do delete(f.data)
		delete(v.frames)
	}
	// frames captured at these ticks; slot ticks land every 2
	ticks := []u32{10, 14, 18, 22, 26, 30, 34, 42, 46, 50}
	for tick in ticks {
		data := make([]u8, 4, context.allocator)
		data[0] = u8(tick)
		append(&v.frames, match.Clip_Video_Frame{tick = tick, data = data})
	}
	// a 40-tick segment ending at 50: window 24 -> last 24 ticks, 12 slots from 26
	frames, start, ok := match.clip_video_pick(&v, 50, 40, 24, context.allocator)
	defer delete(frames)
	testing.expect(t, ok, "the window is covered")
	testing.expect_value(t, start, u32(26)) // >= the segment's begin (10)
	testing.expect_value(t, len(frames), 12)
	// each slot takes the latest frame at or before it; skipped frames repeat the one before
	got := []u8{26, 26, 30, 30, 34, 34, 34, 42, 42, 42, 46, 46}
	for tick, i in got do testing.expect_value(t, frames[i][0], tick)

	// a segment shorter than the window: start moves to the segment's begin, never before
	short, short_start, short_ok := match.clip_video_pick(&v, 20, 10, 24, context.allocator)
	defer delete(short)
	testing.expect(t, short_ok)
	testing.expect_value(t, short_start, u32(10)) // 20 - 5 * 2; the segment began at 10
	testing.expect_value(t, len(short), 5)
	got_short := []u8{10, 10, 14, 14, 18}
	for tick, i in got_short do testing.expect_value(t, short[i][0], tick)
	// a segment whose ticks land on the grid exactly:
	exact, exact_start, exact_ok := match.clip_video_pick(&v, 22, 12, 24, context.allocator)
	defer delete(exact)
	testing.expect(t, exact_ok)
	testing.expect_value(t, exact_start, u32(10)) // 22 - 6 * 2 = 10 = the segment's begin
	testing.expect_value(t, len(exact), 6)
	got_exact := []u8{10, 10, 14, 14, 18, 18}
	for tick, i in got_exact do testing.expect_value(t, exact[i][0], tick)

	// no frame in the segment at all: nothing to write
	empty: match.Clip_Video
	defer delete(empty.frames)
	none, _, none_ok := match.clip_video_pick(&empty, 50, 40, 24, context.allocator)
	defer delete(none)
	testing.expect(t, !none_ok)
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
	testing.expect_value(t, rate, match.CLIP_VIDEO_FPS)
	testing.expect_value(t, scale, 1)
	testing.expect_value(t, menu.clips_video_start_ms(12, n, rate, scale), i32(0)) // video covers the whole segment
	// a segment twice as long as its window: the video is the last window and starts later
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
