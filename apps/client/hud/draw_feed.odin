package hud

import sa "core:container/small_array"
import "core:fmt"
import "core:math"
import "core:strings"

import rl "vendor:raylib"

import res "../../../core/resources"
import "../../../core/utils"
import "../ui"

// What the feed says (feed.odin), and the HUD's other words: the big message, the kill
// feed down the right (or left) with its weapons' icons, the console in the corner, the respawn
// count and my last kill's shot. The original's RenderInterface's texts.

KILL_FEED_LEFT_TEXT :: 45 // a line's start, the kill feed on the left: past the original's icons
KILL_ROW_GAP :: 2 // between the kill feed's lines, past font_weaponmenusize
KILL_GAP :: 8 // KILLCONSOLE_SEPARATE_HEIGHT: above each killer's line
CONSOLE_LINE_HEIGHT :: 1.5 // font_consolelineheight: a console line, in the small font's points
BIG_CONSOLE_SHARE :: 0.40 // of the view's height, at most, the big console may cover while typing
CONSOLE_PROMPT_GAP :: 4 // units kept clear above the chat prompt's line
BIG_MESSAGE_BASELINE :: 420
BIG_MESSAGE_WIDTH :: 0.7 // of the view's, at most
NARROW_WINDOW :: 1024 // pixels: narrower, the kill feed fades behind the scoreboard

// The big message, in the middle, low; fading as its time runs out, narrower to fit.
draw_big_message :: proc(u: ^ui.Ui, feed: ^Feed) {
	big := &feed.big
	if big.ticks <= 0 do return
	text := utils.short_string_text(&big.text)
	alpha := clamp(3 * int(big.ticks) + 25, 0, int(big.color.a))
	font := BIG_FONT
	if w := text_width(u, text, font); w > BIG_MESSAGE_WIDTH * u.width do font.scale *= BIG_MESSAGE_WIDTH * u.width / w
	a := f32(alpha) / 255
	shadow := rl.Color{0, 0, 0, u8(a * a * a * a * f32(alpha))}
	x := (u.width - text_width(u, text, font)) / 2
	write(u, text, {x, BIG_MESSAGE_BASELINE}, font, with_alpha(big.color, alpha), shadow, .Baseline)
}

// Where the kill feed begins, by interface.kill_log_position: at the top on the right
// (the original's), lower on the right, or on the left under the chat, where the icon
// comes first and the lines run past the widest icon.
@(private = "file", rodata)
KILL_FEED_TOP := [res.Kill_Log_Position]f32 {
	.Top_Right   = 60,
	.Lower_Right = 210,
	.Top_Left    = 110,
}

// Where the kill feed begins: its place's top, or at the top on the right below the
// corner's stats, where they reach down past it.
kill_feed_top :: proc(data: ^Hud_Data) -> f32 {
	top := KILL_FEED_TOP[data.kill_log]
	if data.kill_log == .Top_Right do top = max(top, readouts_bottom(data) + 2)
	return top
}

// The kill feed's weapon icons, beside its lines, from `top`.
draw_kill_icons :: proc(u: ^ui.Ui, art: ^Art, feed: ^Feed, place: res.Kill_Log_Position, top: f32, dim: bool) {
	alpha: u8 = 50 if dim && narrow(u) else 255
	gap: f32 = 0
	x := 5 if place == .Top_Left else 605 * wide(u)
	for &kill, row in sa.slice(&feed.kills) {
		if !kill.icon do continue
		gap += KILL_GAP
		at := [2]f32{x, f32(row) * kill_row(u) + top - 1 + gap}
		picture(u, art.guns[kill.weapon], at, {255, 255, 255, alpha}, {0.8, 0.8})
	}
}

// Its lines, right-aligned (or from the left, past the icons), smaller when long; on a
// narrow window, faint behind the scoreboard and fainter while a line is typed.
draw_kill_feed :: proc(u: ^ui.Ui, art: ^Art, feed: ^Feed, place: res.Kill_Log_Position, top: f32, dim, typing: bool) {
	alpha := 245
	if narrow(u) && dim do alpha = 80
	else if narrow(u) && typing do alpha = 180
	gap: f32 = 0
	for &kill, row in sa.slice(&feed.kills) {
		text := utils.short_string_text(&kill.text)
		if kill.icon do gap += KILL_GAP
		font := SMALLEST_FONT if len(text) > 14 else WEAPONS_FONT
		x := art.kill_left_text if place == .Top_Left else 595 * wide(u) - text_width(u, text, font)
		at := [2]f32{x, top + f32(row) * kill_row(u) + gap}
		write(u, text, at, font, with_alpha(kill.color, alpha))
	}
}

// The console in the top-left corner, or while a line is `typing` the big console in its
// place, paged `scroll` lines back; faint behind the scoreboard and the menus, a line
// smaller where it runs past the view.
//
// Only the lines that fit above the chat prompt (and, for the big console, at most
// BIG_CONSOLE_SHARE of the view) are drawn: the waiting room's lobby bar and an
// invitation bar push `top` down, and typing never takes over the screen the game is
// played on. The big console's page size is kept in the feed so chat's scroll clamp
// pages through the whole scrollback.
draw_console :: proc(u: ^ui.Ui, feed: ^Feed, dim, typing: bool, scroll: int, top := f32(1)) {
	lines: []Console_Line
	if typing {
		all := sa.slice(&feed.scrollback)
		shown := min(len(all), console_lines_fit(u, top, BIG_CONSOLE_SHOWN, BIG_CONSOLE_SHARE))
		feed.big_shown = shown
		back := clamp(scroll, 0, max(len(all) - shown, 0))
		lines = all[len(all) - shown - back:][:shown]
	} else {
		all := sa.slice(&feed.console)
		wanted := min(len(all), max(feed.console_length, 0))
		shown := min(wanted, console_lines_fit(u, top, max(wanted, 1)))
		lines = all[len(all) - shown:]
	}
	for &line, i in lines {
		text := utils.short_string_text(&line.text)
		font := SMALLEST_FONT if text_width(u, unmarked(text), SMALL_FONT) > u.width - 10 else SMALL_FONT
		alpha := 60 if dim else 255
		write_marked(u, text, {5, top + f32(i) * console_row(u)}, font, with_alpha(line.color, alpha), with_alpha(feed.var_color, alpha))
	}
}

// The bottom of the console: the top of the chat prompt's line, less a small gap. The
// prompt's baseline is PROMPT_BASELINE (draw_chat.odin), its line one small font high
// above it.
@(private = "file")
console_bottom :: proc(u: ^ui.Ui) -> f32 {
	l := u.hud[SMALL_FONT.style]
	return PROMPT_BASELINE - ui.line_height(u, l.size * SMALL_FONT.scale, l.face) - CONSOLE_PROMPT_GAP
}

// How many console lines fit between `top` and the chat prompt, at most `cap` and, when
// `share` is above zero, at most that share of the view's height; one if there is room
// for a single line, so the console never vanishes entirely.
@(private = "file")
console_lines_fit :: proc(u: ^ui.Ui, top: f32, cap: int, share: f32 = 0) -> int {
	row := console_row(u)
	if row <= 0 do return max(cap, 1)
	avail := console_bottom(u) - top
	if share > 0 do avail = min(avail, f32(ui.VIEW_HEIGHT) * share)
	if avail < row do return 1
	return clamp(int(avail / row), 1, max(cap, 1))
}

// The console's latest lines at a chosen place, over the SSM overlay's map: each on a
// dark plate so it reads, at most `rows` of them, no wider than `max_width`.
draw_console_over :: proc(u: ^ui.Ui, feed: ^Feed, x, y, max_width: f32, rows: int, dim: bool) {
	all := sa.slice(&feed.console)
	lines := all[len(all) - min(len(all), max(feed.console_length, 0)):]
	if rows > 0 && len(lines) > rows do lines = lines[len(lines) - rows:]
	row := console_row(u)
	for &line, i in lines {
		text := utils.short_string_text(&line.text)
		font := SMALLEST_FONT if text_width(u, unmarked(text), SMALL_FONT) > max_width else SMALL_FONT
		w := text_width(u, unmarked(text), font)
		alpha := 70 if dim else 255
		ui.rrect(u, x - 4, y + f32(i) * row - 2, w + 8, row + 3, 3, {6, 8, 14, 178})
		write_marked(u, text, {x, y + f32(i) * row}, font, with_alpha(line.color, alpha), with_alpha(feed.var_color, alpha))
	}
}

// SSM's chat over the fight: player chat only, at most `rows` lines, fading out over
// its last second and removed by the feed clock (no connection/server lines here).
draw_ssm_chat_over :: proc(u: ^ui.Ui, feed: ^Feed, x, y, max_width: f32, rows: int) {
	all := sa.slice(&feed.ssm_chat)
	lines := all[len(all) - min(len(all), rows):]
	row := console_row(u)
	for &line, i in lines {
		alpha := 255
		if line.ticks < 60 do alpha = int(f32(clamp(line.ticks, 0, 60)) / 60 * 255)
		text := utils.short_string_text(&line.text)
		font := SMALLEST_FONT if text_width(u, unmarked(text), SMALL_FONT) > max_width else SMALL_FONT
		w := text_width(u, unmarked(text), font)
		ui.rrect(u, x - 4, y + f32(i) * row - 2, w + 8, row + 3, 3, {6, 8, 14, u8(178 * alpha / 255)})
		write_marked(u, text, {x, y + f32(i) * row}, font, with_alpha(line.color, alpha), with_alpha(feed.var_color, alpha))
	}
}

// `text` at `pos` in `color`, but what a taunt filled in (between VAR_OPEN and VAR_CLOSE)
// in `marked`, the marks themselves left out.
@(private = "file")
write_marked :: proc(u: ^ui.Ui, text: string, pos: [2]f32, font: Lettering, color, marked: rl.Color) {
	x, rest, in_var := pos.x, text, false
	for rest != "" {
		i := strings.index_any(rest, VAR_MARKS)
		part := rest if i < 0 else rest[:i]
		if part != "" {
			write(u, part, {x, pos.y}, font, marked if in_var else color)
			x += text_width(u, part, font)
		}
		if i < 0 do break
		in_var = rest[i] == VAR_OPEN
		rest = rest[i + 1:]
	}
}

// Dead: a box at the top, and the time until I am placed again.
draw_respawn :: proc(u: ^ui.Ui, art: ^Art, mine: ^Mine) {
	if !mine.dead do return
	box(u, art, {180 * wide(u), 1, 300, 22})
	if mine.respawn > 0 {
		write(u, fmt.tprintf("Respawn in... %.1f", f32(mine.respawn) / 60), {200 * wide(u), 4}, MENU_FONT, {255, 65, 55, 255})
	}
}

// My last kill's shot: how far, how long in the air, how many ricochets; pulsing.
draw_shot :: proc(u: ^ui.Ui, feed: ^Feed, seconds: f64) {
	shot := &feed.shot
	if shot.ticks <= 0 do return
	color := rl.Color{230, 65, 60, u8(150 + abs(math.sin(5.1 * seconds)) * 100)}
	write(u, fmt.tprintf("DISTANCE: %.2fm", shot.distance), {390 * wide(u), 431}, SMALL_FONT, color)
	write(u, fmt.tprintf("AIRTIME: %.2fs", shot.airtime), {228 * wide(u), 431}, SMALL_FONT, color)
	if shot.ricochets > 0 do write(u, fmt.tprintf("RICOCHETS: %d", shot.ricochets), {62 * wide(u), 431}, SMALL_FONT, color)
}

@(private = "file")
narrow :: proc(u: ^ui.Ui) -> bool {
	return u.width * u.scale < NARROW_WINDOW
}

// A kill feed line's height: its font's size in points, and a gap, as the original's.
@(private = "file")
kill_row :: proc(u: ^ui.Ui) -> f32 {
	return u.hud[.Weapons].size / ui.POINT + KILL_ROW_GAP
}

// A console line's height: its font's size in points, times font_consolelineheight.
@(private = "file")
console_row :: proc(u: ^ui.Ui) -> f32 {
	return CONSOLE_LINE_HEIGHT * u.hud[.Small].size / ui.POINT
}
