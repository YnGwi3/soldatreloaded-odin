package draw

import "core:fmt"

import rl "vendor:raylib"

// The SSF3 special/power VFX: compact transparent sprite sheets made from the CC0
// Brackeys VFX bundle the user supplied (scripts/ssf3_sparks.py). Each sheet is a grid
// of equal cells; the game draws one cell at a time at a small, old-effect-sized scale.
// The sheets are loaded directly as textures beside the SSF3 background, not part of
// the mod's world atlas.
Ssf3_Fx :: enum {
	Fire,           // fire_point.png: orange fireball/impact
	Fire_Blue,      // fire_blue.png: blue-palette fireball (Hadouken)
	Wavy_Blue,      // wavy_blue.png: blue flame wisp (Hadouken projectile/guard)
	Electric_Ring,  // electric_ring.png: blue electric ring
	Electric_Green, // electric_green.png: Blanka-green electric ring
	Big_Hit,        // big_hit.png: white/yellow impact star
	Blood_Impact,   // blood_impact.png: red hit splat
}

Ssf3_Sheet :: struct {
	texture: rl.Texture2D,
	cols:    int,
	rows:    int,
	frames:  int,
	cell:    f32, // source cell size in pixels
}

Ssf3_Art :: struct {
	sheets: [Ssf3_Fx]Ssf3_Sheet,
	loaded: bool,
}

@(private = "file", rodata)
SSF3_FX_FILES := [Ssf3_Fx]struct {
	file:   string,
	cols:   int,
	rows:   int,
	frames: int,
	cell:   f32,
} {
	.Fire           = {"fire_point.png", 6, 5, 30, 64},
	.Fire_Blue      = {"fire_blue.png", 6, 5, 30, 64},
	.Wavy_Blue      = {"wavy_blue.png", 6, 5, 30, 64},
	.Electric_Ring  = {"electric_ring.png", 6, 5, 30, 96},
	.Electric_Green = {"electric_green.png", 6, 5, 30, 96},
	.Big_Hit        = {"big_hit.png", 6, 5, 12, 96},
	.Blood_Impact   = {"blood_impact.png", 6, 5, 30, 48},
}

ssf3_art_load :: proc(art: ^Ssf3_Art) {
	if art.loaded do return
	for info, fx in SSF3_FX_FILES {
		tex := rl.LoadTexture(fmt.ctprintf("data/ssf3/sparks/%s", info.file))
		if tex.id != 0 {
			rl.SetTextureFilter(tex, .BILINEAR)
			rl.SetTextureWrap(tex, .CLAMP)
		}
		art.sheets[fx] = {texture = tex, cols = info.cols, rows = info.rows, frames = info.frames, cell = info.cell}
	}
	art.loaded = true
}

ssf3_art_destroy :: proc(art: ^Ssf3_Art) {
	if !art.loaded {
		art^ = {}
		return
	}
	for &sheet in art.sheets {
		if sheet.texture.id != 0 do rl.UnloadTexture(sheet.texture)
	}
	art^ = {}
}

// Draw frame `frame` of `fx` centred at window-pixel `at`, at `size` pixels square,
// turned by `angle` radians and tinted `tint`. The current matrix is the overlay's
// translated view space (match_draw already pushed the view's origin).
ssf3_draw_fx_px :: proc(art: ^Ssf3_Art, fx: Ssf3_Fx, frame: int, at: [2]f32, size: f32, angle: f32, tint: rl.Color) {
	if !art.loaded || size <= 0 do return
	sheet := &art.sheets[fx]
	if sheet.texture.id == 0 || sheet.frames <= 0 do return
	f := ((frame % sheet.frames) + sheet.frames) % sheet.frames
	col := f % sheet.cols
	row := f / sheet.cols
	src := rl.Rectangle{f32(col) * sheet.cell, f32(row) * sheet.cell, sheet.cell, sheet.cell}
	dst := rl.Rectangle{at.x, at.y, size, size}
	rl.DrawTexturePro(sheet.texture, src, dst, {size / 2, size / 2}, angle * 180 / 3.141592653589793, tint)
}
