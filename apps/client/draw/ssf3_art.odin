package draw

import "core:fmt"

import res "../../../core/resources"
import "../../../core/utils"

// The SSF3 minigame's pixel effects: the mod's own Soldat spark images (sparks-gfx:
// lilfire, plomyk, jetfire, spawnspark, lilblood, stuff and the explosion frames) packed
// into a small atlas of their own. They replace the old flat neon circles/rectangles, so
// hits, flames and the Hadouken/Electric/Yoga effects look like Soldat's own sparks
// instead of generated blocks.
Ssf3_Sprite :: enum {
	Fire,   // lilfire.png: a small fireball / ember
	Flame,  // plomyk.png: a larger flame
	Spark,  // spawnspark.png: a spawn/electric spark (black-keyed)
	Blood,  // lilblood.png: a hit splat
	Stuff,  // stuff.png: debris/energy bits
	Jet,    // jetfire.png: a jet/wash flame
}

Ssf3_Art :: struct {
	book:       Sprite_Book,
	sprites:    [Ssf3_Sprite]Sprite,
	explosions: [EXPLOSION_FRAMES]Sprite,
	loaded:     bool,
}

ssf3_art_load :: proc(art: ^Ssf3_Art, mod: res.Mod) {
	if art.loaded do return
	sprite_book_open(&art.book, mod, 512)
	listings := source_listings()
	src := Source{mod = art.book.mod, atlas = &art.book.atlas, listings = listings}
	art.sprites[.Fire] = sprite_load(src, "sparks-gfx/lilfire.png", res.COLOR_KEY)
	art.sprites[.Flame] = sprite_load(src, "sparks-gfx/plomyk.png", res.COLOR_KEY)
	art.sprites[.Spark] = sprite_load(src, "sparks-gfx/spawnspark.png", res.BLACK_KEY)
	art.sprites[.Blood] = sprite_load(src, "sparks-gfx/lilblood.png", res.COLOR_KEY)
	art.sprites[.Stuff] = sprite_load(src, "sparks-gfx/stuff.png", res.COLOR_KEY)
	art.sprites[.Jet] = sprite_load(src, "sparks-gfx/jetfire.png", res.COLOR_KEY)
	for i in 0 ..< EXPLOSION_FRAMES {
		name := fmt.tprintf("explode%d.png", i + 1)
		art.explosions[i] = sprite_load(src, fmt.tprintf("sparks-gfx/explosion/%s", name), res.COLOR_KEY)
	}
	art.loaded = true
}

ssf3_art_destroy :: proc(art: ^Ssf3_Art) {
	if !art.loaded {
		art^ = {}
		return
	}
	sprite_book_close(&art.book)
	art^ = {}
}

// Draw one sprite at window-pixel `at`, scaled so its longest side is `size` pixels,
// turned by `angle` radians and tinted `color`. The current raylib matrix is used (the
// SSF3 overlay draws in the view's translated pixel space); callers wrap with
// ALPHA_PREMULTIPLY, as the gostek preview does.
ssf3_draw_sprite_px :: proc(art: ^Ssf3_Art, sprite: Sprite, at: [2]f32, size: f32, angle: f32, color: utils.Rgba) {
	if !art.loaded || sprite.image.texture.id == 0 || size <= 0 || sprite.size.x <= 0 || sprite.size.y <= 0 do return
	scale := [2]f32{size / sprite.size.x, size / sprite.size.y}
	draw_turned(sprite.image, sprite.size, at, {0.5, 0.5}, scale, angle, color)
}

ssf3_draw_kind_px :: proc(art: ^Ssf3_Art, kind: Ssf3_Sprite, at: [2]f32, size: f32, angle: f32, color: utils.Rgba) {
	ssf3_draw_sprite_px(art, art.sprites[kind], at, size, angle, color)
}

ssf3_draw_explosion_px :: proc(art: ^Ssf3_Art, frame: int, at: [2]f32, size: f32, angle: f32, color: utils.Rgba) {
	i := clamp(frame, 0, EXPLOSION_FRAMES - 1)
	ssf3_draw_sprite_px(art, art.explosions[i], at, size, angle, color)
}
