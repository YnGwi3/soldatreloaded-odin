package clipvideo

// The MJPEG AVI a clip's video comes in: what apps/client/match/clip_video.odin writes
// and the platform serves. A RIFF/AVI with LIST hdrl (avih and one vids/MJPG stream's
// strh and strf) and LIST movi of JPEG frames, one `NNdc` chunk each (`00dc` from the
// game's writer; a `dc` chunk of any two-digit stream number is taken as a frame), each
// padded to an even length, with no index. Only the chunks are walked here: the JPEGs
// stay encoded in the AVI's bytes until the player shows them.
//
// `parse_avi` returns the frames as slices into the bytes it is given, so those bytes
// must outlive the info; `avi_info_destroy` frees only the frame slice (with the
// allocator `parse_avi` was given).
//
// What is read:
//   - fps from the video stream's dwRate / dwScale; without a usable rate, from avih's
//     dwMicroSecPerFrame (as 1_000_000 / micros)
//   - width and height from the video stream's strf (BITMAPINFOHEADER biWidth/biHeight,
//     a negative height being top-down), else strh's rcFrame, else avih
//   - the frames from LIST movi: every `NNdc` chunk in order, other chunks (`00wb`,
//     `idx1`, `JUNK`, ...) skipped; a `LIST rec ` group inside movi is walked. The
//     header's frame count is not trusted: the chunks are the frames.
// The chunks' sizes are clamped to the RIFF bytes; a movi chunk cut short ends the
// frames. JPEG bytes are not validated here (the player decodes them lazily).

AVI_Info :: struct {
	width, height: int,
	rate, scale:   int,    // the video stream's dwRate / dwScale: frames a second
	fps:           f64,    // rate / scale
	frames:        [][]u8, // JPEG bytes of each video chunk, slices into the parsed bytes
	frame_count:   int,
	duration:      f64, // seconds: frame_count * scale / rate
}

AVI_MAX_DIM :: 16384 // a frame wider or taller than this isn't a clip video

// The AVI `data` read: its video stream's shape and rate, its frames and how long they
// run; false when it isn't a RIFF/AVI, has no video frames or no usable size and rate.
// `frames` is allocated with `allocator`; the frames' bytes point into `data`.
parse_avi :: proc(data: []u8, allocator := context.allocator) -> (info: AVI_Info, ok: bool) {
	if len(data) < 12 || string(data[0:4]) != "RIFF" || string(data[8:12]) != "AVI " do return {}, false
	header: AVI_Header
	frames := make([dynamic][]u8, 0, 32, allocator)
	for at := 12; at + 8 <= len(data); {
		id, body, size, next, _, cok := avi_chunk_at(data, at, len(data))
		if !cok do break
		if id == "LIST" && size >= 4 {
			switch string(data[body:body + 4]) {
			case "hdrl":
				avi_scan_hdrl(data, body + 4, body + size, &header)
			case "movi":
				avi_scan_movi(data, body + 4, body + size, &frames)
			}
		}
		at = next
	}
	width, height := header.width, header.height
	if width <= 0 || height <= 0 {
		width, height = header.avih_width, header.avih_height
	}
	rate, scale := header.rate, header.scale
	if rate <= 0 || scale <= 0 {
		rate, scale = 0, 0
		if header.micros > 0 {
			rate, scale = 1_000_000, header.micros // avih's microseconds a frame
		}
	}
	if width <= 0 || height <= 0 || width > AVI_MAX_DIM || height > AVI_MAX_DIM ||
	   rate <= 0 || scale <= 0 || len(frames) == 0 {
		delete(frames)
		return {}, false
	}
	info = AVI_Info{
		width       = width,
		height      = height,
		rate        = rate,
		scale       = scale,
		fps         = f64(rate) / f64(scale),
		frames      = frames[:],
		frame_count = len(frames),
		duration    = f64(len(frames)) * f64(scale) / f64(rate),
	}
	return info, true
}

// The frame slice `parse_avi` made let go. The AVI bytes it points into are the caller's.
avi_info_destroy :: proc(info: ^AVI_Info, allocator := context.allocator) {
	if info == nil do return
	delete(info.frames, allocator)
	info^ = {}
}

@(private = "file")
AVI_Header :: struct {
	avih:                   bool,
	micros:                 int, // avih dwMicroSecPerFrame
	avih_width, avih_height: int,
	width, height:          int, // the video stream's, when its strf or rcFrame gave them
	rate, scale:            int, // the video stream's
	video:                  bool, // a vids stream was found
}

// A chunk at `at`, inside the bytes ending at `end`: its id, body, size clamped to
// `end`, next chunk's offset, whether the whole chunk was there, and false at the end
// or on a malformed size.
@(private = "file")
avi_chunk_at :: proc(data: []u8, at, end: int) -> (id: string, body, size, next: int, full, ok: bool) {
	if at < 0 || at + 8 > end do return "", 0, 0, 0, false, false
	raw := int(le_u32(data, at + 4))
	if raw < 0 do return "", 0, 0, 0, false, false
	id = string(data[at:at + 4])
	body = at + 8
	avail := end - body
	full = raw <= avail
	size = min(raw, avail)
	next = body + raw + (raw & 1)
	if next <= at do return "", 0, 0, 0, false, false
	return id, body, size, next, full, true
}

// A frame chunk's id: two digits and "dc" (`00dc`, `01dc`, ...).
@(private = "file")
avi_is_video_chunk :: proc(id: string) -> bool {
	if len(id) != 4 do return false
	if id[2] != 'd' || id[3] != 'c' do return false
	return id[0] >= '0' && id[0] <= '9' && id[1] >= '0' && id[1] <= '9'
}

// LIST hdrl's chunks: avih, and LIST strl groups to find the video stream in.
@(private = "file")
avi_scan_hdrl :: proc(data: []u8, start, end: int, h: ^AVI_Header) {
	for at := start; at + 8 <= end; {
		id, body, size, next, _, ok := avi_chunk_at(data, at, end)
		if !ok do break
		if id == "LIST" && size >= 4 {
			if string(data[body:body + 4]) == "strl" {
				avi_scan_strl(data, body + 4, body + size, h)
			} else {
				avi_scan_hdrl(data, body + 4, body + size, h) // a nested list: look inside
			}
		} else if id == "avih" && !h.avih && size >= 40 {
			// MainAVIHeader: dwMicroSecPerFrame 0, dwTotalFrames 16, dwWidth 32, dwHeight 36
			h.avih = true
			h.micros = int(le_u32(data, body))
			h.avih_width = int(le_u32(data, body + 32))
			h.avih_height = int(le_u32(data, body + 36))
		}
		at = next
	}
}

// One LIST strl: the first vids stream's strh and strf are taken; other streams
// (audio, or a second video stream) are left alone.
@(private = "file")
avi_scan_strl :: proc(data: []u8, start, end: int, h: ^AVI_Header) {
	if h.video do return
	have_strh, is_video := false, false
	rate, scale, rc_w, rc_h := 0, 0, 0, 0
	have_strf, w, hgt := false, 0, 0
	for at := start; at + 8 <= end; {
		id, body, size, next, _, ok := avi_chunk_at(data, at, end)
		if !ok do break
		switch id {
		case "strh":
			// AVIStreamHeader: fccType 0, dwScale 20, dwRate 24, rcFrame 48 (four u16)
			if !have_strh && size >= 56 {
				have_strh = true
				is_video = string(data[body:body + 4]) == "vids"
				scale = int(le_u32(data, body + 20))
				rate = int(le_u32(data, body + 24))
				rc_w = int(le_u16(data, body + 52)) - int(le_u16(data, body + 48))
				rc_h = int(le_u16(data, body + 54)) - int(le_u16(data, body + 50))
			}
		case "strf":
			// BITMAPINFOHEADER: biWidth 4, biHeight 8
			if !have_strf && size >= 40 {
				have_strf = true
				w = int(i32(le_u32(data, body + 4)))
				hgt = int(i32(le_u32(data, body + 8)))
				if w < 0 do w = -w
				if hgt < 0 do hgt = -hgt // a negative height is a top-down bitmap
			}
		}
		at = next
	}
	if !have_strh || !is_video do return
	h.video = true
	h.rate, h.scale = rate, scale
	if have_strf && w > 0 && hgt > 0 {
		h.width, h.height = w, hgt
	} else if rc_w > 0 && rc_h > 0 {
		h.width, h.height = rc_w, rc_h
	}
}

// LIST movi's chunks: each video chunk's JPEG bytes appended, other chunks skipped, a
// `LIST rec ` group walked. A chunk cut short ends the frames.
@(private = "file")
avi_scan_movi :: proc(data: []u8, start, end: int, frames: ^[dynamic][]u8) {
	for at := start; at + 8 <= end; {
		id, body, size, next, full, ok := avi_chunk_at(data, at, end)
		if !ok || !full do break
		if id == "LIST" && size >= 4 {
			if string(data[body:body + 4]) == "rec " {
				avi_scan_movi(data, body + 4, body + size, frames)
			}
		} else if avi_is_video_chunk(id) {
			append(frames, data[body:body + size])
		}
		at = next
	}
}
