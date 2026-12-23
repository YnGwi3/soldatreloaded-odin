package match

// Fast RGBA downsampling for clip frames, the screen image made the preset's size before
// JPEG encoding. The input is top-down RGBA bytes, the shape raylib's screen readback
// gives and the JPEG encoder and our AVI take. It is pure CPU code, so the worker thread
// can run it; no raylib image call is involved.
//
// A 2x2 box step averages every source pixel instead of sampling only some of them, and
// is used while both sides are at least twice the target (the usual 1080p/1440p/4K to
// 960/1280/1920 reductions). Once a side is less than twice the target, a fixed-point
// bilinear sample takes over. This is much faster than stb's high-quality resize for
// these reductions (about 5 ms instead of 24 ms for 4K -> 960 here) and avoids the
// aliasing of point sampling. Allocator owns the returned bytes; nil on bad input.

clip_resize_rgba :: proc(src: []u8, sw, sh, dw, dh: int, allocator := context.allocator) -> []u8 {
	if sw <= 0 || sh <= 0 || dw <= 0 || dh <= 0 do return nil
	if len(src) < sw * sh * 4 do return nil

	cur := src
	cur_w, cur_h := sw, sh
	owned := false
	for cur_w >= dw * 2 && cur_h >= dh * 2 && cur_w % 2 == 0 && cur_h % 2 == 0 {
		nw, nh := cur_w / 2, cur_h / 2
		if nw < dw || nh < dh do break
		next := make([]u8, nw * nh * 4, allocator)
		clip_resize_box2(cur, cur_w, cur_h, next)
		if owned do delete(cur, allocator)
		cur, cur_w, cur_h, owned = next, nw, nh, true
	}
	if cur_w == dw && cur_h == dh {
		if owned do return cur
		out := make([]u8, dw * dh * 4, allocator)
		copy(out, cur[:dw * dh * 4])
		return out
	}
	out := make([]u8, dw * dh * 4, allocator)
	clip_resize_bilinear(cur, cur_w, cur_h, dw, dh, out)
	if owned do delete(cur, allocator)
	return out
}

// One 2x2 box halving step: every output pixel is the average of its four source pixels.
@(private = "file")
clip_resize_box2 :: proc(src: []u8, sw, sh: int, out: []u8) {
	dw, dh := sw / 2, sh / 2
	sp := raw_data(src)
	op := raw_data(out)
	#no_bounds_check for y in 0 ..< dh {
		rb0 := (y * 2) * sw * 4
		rb1 := rb0 + sw * 4
		ob := y * dw * 4
		for x in 0 ..< dw {
			i0 := rb0 + x * 8
			i1 := rb1 + x * 8
			j := ob + x * 4
			op[j] = u8((u32(sp[i0]) + u32(sp[i0 + 4]) + u32(sp[i1]) + u32(sp[i1 + 4])) >> 2)
			op[j + 1] = u8((u32(sp[i0 + 1]) + u32(sp[i0 + 5]) + u32(sp[i1 + 1]) + u32(sp[i1 + 5])) >> 2)
			op[j + 2] = u8((u32(sp[i0 + 2]) + u32(sp[i0 + 6]) + u32(sp[i1 + 2]) + u32(sp[i1 + 6])) >> 2)
			op[j + 3] = u8((u32(sp[i0 + 3]) + u32(sp[i0 + 7]) + u32(sp[i1 + 3]) + u32(sp[i1 + 7])) >> 2)
		}
	}
}

// Bilinear resample with the x weights worked out once for the row and 8-bit fixed point
// weights in the inner loop.
@(private = "file")
clip_resize_bilinear :: proc(src: []u8, sw, sh, dw, dh: int, out: []u8) {
	x0s := make([]int, dw)
	x1s := make([]int, dw)
	wxs := make([]int, dw)
	defer delete(x0s)
	defer delete(x1s)
	defer delete(wxs)
	for x in 0 ..< dw {
		fx := (f64(x) + 0.5) * f64(sw) / f64(dw) - 0.5
		if fx < 0 do fx = 0
		ix := int(fx)
		if ix >= sw do ix = sw - 1
		x0s[x] = ix
		x1s[x] = min(ix + 1, sw - 1)
		wxs[x] = int((fx - f64(ix)) * 256 + 0.5)
	}
	sp := raw_data(src)
	op := raw_data(out)
	#no_bounds_check for y in 0 ..< dh {
		fy := (f64(y) + 0.5) * f64(sh) / f64(dh) - 0.5
		if fy < 0 do fy = 0
		iy := int(fy)
		if iy >= sh do iy = sh - 1
		iy1 := min(iy + 1, sh - 1)
		wy := int((fy - f64(iy)) * 256 + 0.5)
		omwy := 256 - wy
		rb0 := iy * sw * 4
		rb1 := iy1 * sw * 4
		ob := y * dw * 4
		for x in 0 ..< dw {
			a := rb0 + x0s[x] * 4
			b := rb0 + x1s[x] * 4
			c := rb1 + x0s[x] * 4
			d := rb1 + x1s[x] * 4
			wx := wxs[x]
			omwx := 256 - wx
			j := ob + x * 4
			top := int(sp[a]) * omwx + int(sp[b]) * wx
			bot := int(sp[c]) * omwx + int(sp[d]) * wx
			op[j] = u8((top * omwy + bot * wy + 32768) >> 16)
			top = int(sp[a + 1]) * omwx + int(sp[b + 1]) * wx
			bot = int(sp[c + 1]) * omwx + int(sp[d + 1]) * wx
			op[j + 1] = u8((top * omwy + bot * wy + 32768) >> 16)
			top = int(sp[a + 2]) * omwx + int(sp[b + 2]) * wx
			bot = int(sp[c + 2]) * omwx + int(sp[d + 2]) * wx
			op[j + 2] = u8((top * omwy + bot * wy + 32768) >> 16)
			top = int(sp[a + 3]) * omwx + int(sp[b + 3]) * wx
			bot = int(sp[c + 3]) * omwx + int(sp[d + 3]) * wx
			op[j + 3] = u8((top * omwy + bot * wy + 32768) >> 16)
		}
	}
}
