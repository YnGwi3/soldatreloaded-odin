package hud

import "core:fmt"

import rl "vendor:raylib"

import network "../../../core/network"
import "../ui"

// The server's pause: the whole view dimmed, a banner saying who paused it and who can
// unpause. It is drawn above the HUD and the net graph; the chat prompt is drawn again
// over it so the pauser can type !up. The idle deathmatch waiting room's paused round has
// no Pause message, so it never shows this banner.

@(private = "file") PAUSE_DIM :: rl.Color{0, 0, 0, 128}
@(private = "file") PAUSE_FILL :: rl.Color{10, 13, 21, 248}
@(private = "file") PAUSE_BANNER_H :: f32(146)

draw_pause :: proc(u: ^ui.Ui, data: ^Hud_Data) {
	if !data.server_paused do return
	ui.rect(u, 0, 0, u.width, ui.VIEW_HEIGHT, PAUSE_DIM)

	bw := clamp(u.width - 120, 420, 560)
	bx := (u.width - bw) / 2
	by := f32(150)
	ui.box(u, bx, by, bw, PAUSE_BANNER_H, PAUSE_FILL, ui.WARN)

	pause_text_mid(u, ui.TITLE, "GAME PAUSED", u.width / 2, by + 16, ui.WARN)
	ui.rule(u, bx + 24, bx + bw - 24, by + 48, ui.LINE)

	admin := data.pause_by_slot == network.PAUSE_NO_PLAYER
	me := data.pause_by_slot == u8(data.me)
	name := data.pause_by_name
	if name == "" do name = "a player"
	body, hint: string
	hint_extra: string
	switch {
	case admin:
		body = "An admin paused the game."
		hint = "An admin can unpause it."
	case me:
		body = "You paused the game."
		hint = "Type !up in chat to resume."
		hint_extra = "Each player may pause once per map."
	case:
		body = fmt.tprintf("Paused by %s", name)
		hint = fmt.tprintf("Only %s can unpause.", name)
	}
	pause_text_mid(u, ui.BOLD, body, u.width / 2, by + 62, ui.TEXT)
	pause_text_mid(u, ui.BODY, hint, u.width / 2, by + 88, ui.TEXT)
	if hint_extra != "" do pause_text_mid(u, ui.TINY, hint_extra, u.width / 2, by + 108, ui.MUTED)
}

@(private = "file")
pause_text_mid :: proc(u: ^ui.Ui, style: ui.Style, text: string, cx, y: f32, color: rl.Color) {
	ui.write(u, style, text, {cx - ui.width_of(u, style, text) / 2, y}, color)
}
