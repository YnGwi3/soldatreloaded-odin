package queue

// The gather queue's limbo popup: what a player who is queued for the public gather may
// do while the queue fills. It is drawn over the client hub (menu) and over the match's
// waiting room, so both call the same layout, drawing and hit testing here.
//
// The player is queued and in neither mini-game. The popup offers:
//   - WAIT & MINIMIZE TO WIDGET: turn the window into the always-on-top, draggable queue
//     widget and use the desktop; the game returns when six are ready.
//   - PLAY DEATHMATCH / PLAY SUPER SOLDAT MATES: join that waiting-room mini-game.
//   - NOT NOW: stay where they are; the Gather page's QUEUE OPTIONS reopens it.
// The mini-game rows come from MINI_GAMES below: add an online.Mini_Game there to offer
// another one.
//
// While six are queued and the acceptance window runs, the popup can also draw the
// ACCEPT panel itself. That is the fallback when the hub cannot open the match yet (the
// map is still loading): the match normally owns ACCEPT (match/gather.odin).
//
//   queue.odin   shared types and the queue's names
//   limbo.odin   this: the limbo popup
//   widget.odin  the queue widget

import "core:fmt"
import "core:strings"

import rl "vendor:raylib"
import rlgl "vendor:raylib/rlgl"

import network "../../../core/network"
import "../../../core/utils"
import "../online"
import "../ui"

LIMBO_MAX_GAMES :: 4 // future mini-games: online.Mini_Game, and MINI_GAMES below

Mini_Game_Info :: struct {
	game:  online.Mini_Game,
	label: string,
}

// The mini-games the limbo popup offers, in order. Adding one means an online.Mini_Game
// value, its entry here, and its action when chosen (menu -> main -> online.Mini_Game).
@(rodata)
MINI_GAMES := [?]Mini_Game_Info{
	{.Deathmatch, "PLAY DEATHMATCH"},
	{.Ssm, "PLAY SUPER SOLDAT MATES"},
}

Mini_Game_Choice :: struct {
	game:    online.Mini_Game,
	label:   string,
	note:    string, // what it is, its status, or why it is disabled
	enabled: bool,
}

Limbo_Model :: struct {
	count:          int,
	left:           int,
	names:          [network.GATHER_ROSTER_MAX]string,
	name_count:     int,
	accepting:      bool, // the acceptance window is open (the hub's fallback panel)
	accept_seconds: u16,
	accept_ready:   bool,
	accept_count:   u8,
	accept_flags:   [network.GATHER_ROSTER_MAX]bool,
	in_game:        bool, // over the match (the waiting room) rather than the hub
	wait_note:      string,
	dismiss_note:   string,
	games:          [LIMBO_MAX_GAMES]Mini_Game_Choice,
	game_count:     int,
}

Limbo_Box :: struct {
	x, y, w, h: f32,
}

Limbo_Layout :: struct {
	x, y, w, h:      f32,
	names_y:         f32,
	names_col_w:     f32,
	choices_y:       f32,
	dismiss_note_y:  f32,
	wait:            Limbo_Box,
	games:           [LIMBO_MAX_GAMES]Limbo_Box,
	dismiss:         Limbo_Box,
	accept:          Limbo_Box,
	decline:         Limbo_Box,
}

// What a click on the limbo popup asks for.
Limbo_Click :: struct {
	action: Limbo_Action,
	game:   online.Mini_Game,
}

Limbo_Action :: enum {
	None,
	Wait_Widget,
	Play_Mini_Game,
	Accept,
	Decline,
	Dismiss,
}

// The popup's content from the line's gather state. `map_ready` is false while the hub's
// map is still coming: the mini-games need the match, so they wait for it (the widget
// and the acceptance panel do not).
limbo_model :: proc(line: ^online.Line, in_game, map_ready: bool) -> (m: Limbo_Model) {
	m.in_game = in_game
	m.wait_note = "Use your desktop while you wait. Drag the widget anywhere; the game returns when the gather is ready."
	m.dismiss_note = "Your queue place is kept while you choose. NOT NOW keeps waiting here; QUEUE OPTIONS on the Gather page reopens this."
	if in_game {
		m.wait_note = "Minimize the game to a small queue widget. Drag it anywhere; the game returns when the gather is ready."
		m.dismiss_note = "Your queue place is kept while you choose. NOT NOW keeps waiting in the lobby; QUEUE OPTIONS on the Gather page reopens this."
	}
	if line == nil || !online.line_live(line) || !line.gather_known do return
	state := &line.gather
	signed_in := line.hello.token.length > 0
	pui := online.gather_party_ui(state, &line.gather_party, line.gather_party_known, u8(line.slot), signed_in)
	m.count = int(state.queue_count)
	m.left = max(6 - m.count, 0)
	m.name_count = online.gather_queue_names(state, &m.names)
	m.accepting = state.phase == .Accept && pui.queued
	m.accept_seconds = state.vote_seconds
	m.accept_ready = state.accept_ready
	m.accept_count = state.accept_count
	for i in 0 ..< network.GATHER_ROSTER_MAX do m.accept_flags[i] = state.queue_accepts[i]
	if m.accepting do return

	for info in MINI_GAMES {
		if m.game_count >= LIMBO_MAX_GAMES do break
		c := Mini_Game_Choice{game = info.game, label = info.label}
		switch info.game {
		case .None:
			continue
		case .Deathmatch:
			dm_map := utils.short_string_text(&state.dm_map)
			title := queue_map_title(dm_map)
			what := "Free-for-all deathmatch"
			if title != "" do what = fmt.tprintf("%s · %s", what, title)
			players := int(state.dm_count)
			switch {
			case !signed_in:
				c.note = "Sign in to join the deathmatch."
			case !map_ready:
				c.note = "Loading the map..."
			case players == 0:
				c.note = fmt.tprintf("%s · be the first in", what)
				c.enabled = true
			case:
				c.note = fmt.tprintf("%s · %d player%s in", what, players, "" if players == 1 else "s")
				c.enabled = true
			}
		case .Ssm:
			can_join, note := online.ssm_can_join(&line.ssm, line.ssm_known, u8(line.slot), signed_in)
			switch {
			case !map_ready:
				c.note = "Loading the map..."
			case !can_join:
				c.note = note
			case:
				c.enabled = true
				c.note = online.ssm_status(&line.ssm, line.ssm_frame_known, &line.ssm_frame)
			}
		}
		m.games[m.game_count] = c
		m.game_count += 1
	}
	return
}

// The five or six map names as the game writes them: the mode prefix dropped.
@(private = "file")
queue_map_title :: proc(name: string) -> string {
	if strings.has_prefix(name, "ctf_") do return name[4:]
	if strings.has_prefix(name, "dm_") do return name[3:]
	return name
}

// The panel and its controls, in the view's units (the view is 480 tall).
limbo_layout :: proc(m: ^Limbo_Model, view_w: f32) -> (l: Limbo_Layout) {
	if m.accepting {
		l.w = clamp(view_w - 120, 430, 520)
		l.x = (view_w - l.w) / 2
		l.y = (ui.VIEW_HEIGHT - 300) / 2
		l.h = 300
		l.accept = {l.x + l.w / 2 - 160, l.y + 222, 150, 34}
		l.decline = {l.x + l.w / 2 + 10, l.y + 222, 150, 34}
		return
	}
	games := clamp(m.game_count, 0, LIMBO_MAX_GAMES)
	content_h := 214 + f32(games) * 44 + f32(max(games - 1, 0)) * 6 + 12 + 30 + 16
	l.w = clamp(view_w - 140, 460, 540)
	l.x = (view_w - l.w) / 2
	l.h = content_h
	l.y = (ui.VIEW_HEIGHT - l.h) / 2
	l.names_y = l.y + 82
	l.names_col_w = (l.w - 40 - 12) / 2
	l.choices_y = l.y + 144
	l.wait = {l.x + 20, l.y + 162, l.w - 40, 44}
	gy := l.y + 214
	for i in 0 ..< games {
		l.games[i] = {l.x + 20, gy, l.w - 40, 44}
		gy += 44 + 6
	}
	l.dismiss_note_y = gy + 8
	l.dismiss = {l.x + (l.w - 160) / 2, gy + 26, 160, 30}
	return
}

@(private = "file")
inside :: proc(point: rl.Vector2, b: Limbo_Box) -> bool {
	return point.x >= b.x && point.x < b.x + b.w && point.y >= b.y && point.y < b.y + b.h
}

// What `point` (in view units) clicks on the popup, if anything.
limbo_click :: proc(m: ^Limbo_Model, l: ^Limbo_Layout, point: rl.Vector2) -> (c: Limbo_Click) {
	if m.accepting {
		if !m.accept_ready && inside(point, l.accept) do return {action = .Accept}
		if inside(point, l.decline) do return {action = .Decline}
		return
	}
	if inside(point, l.wait) do return {action = .Wait_Widget}
	for i in 0 ..< min(m.game_count, LIMBO_MAX_GAMES) {
		if m.games[i].enabled && inside(point, l.games[i]) do return {action = .Play_Mini_Game, game = m.games[i].game}
	}
	if inside(point, l.dismiss) do return {action = .Dismiss}
	return
}

// ---------------------------------------------------------------------------------
// Drawing

@(private = "file")
write_mid :: proc(u: ^ui.Ui, style: ui.Style, text: string, cx, y: f32, color: rl.Color) {
	ui.write(u, style, text, {cx - ui.width_of(u, style, text) / 2, y}, color)
}

@(private = "file")
write_right :: proc(u: ^ui.Ui, style: ui.Style, text: string, right, y: f32, color: rl.Color) {
	ui.write(u, style, text, {right - ui.width_of(u, style, text), y}, color)
}

// `text` on one line at `x, y`, made smaller to fit `width`, and cut with an ellipsis if
// it still doesn't.
@(private = "file")
write_fit :: proc(u: ^ui.Ui, style: ui.Style, text: string, x, y, width: f32, color: rl.Color) {
	s := style
	for s.size > 7 && ui.width_of(u, s, text) > width do s.size -= 0.25
	fitted := text
	if ui.width_of(u, s, fitted) > width {
		for n := len(fitted); n > 0; n -= 1 {
			cut := strings.concatenate({fitted[:n], "..."}, context.temp_allocator)
			if ui.width_of(u, s, cut) <= width {
				fitted = cut
				break
			}
		}
	}
	ui.write(u, s, fitted, {x, y}, color)
}

@(private = "file")
write_mid_fit :: proc(u: ^ui.Ui, style: ui.Style, text: string, cx, y, width: f32, color: rl.Color) {
	s := style
	for s.size > 7 && ui.width_of(u, s, text) > width do s.size -= 0.25
	fitted := text
	if ui.width_of(u, s, fitted) > width {
		for n := len(fitted); n > 0; n -= 1 {
			cut := strings.concatenate({fitted[:n], "..."}, context.temp_allocator)
			if ui.width_of(u, s, cut) <= width {
				fitted = cut
				break
			}
		}
	}
	ui.write(u, s, fitted, {cx - ui.width_of(u, s, fitted) / 2, y}, color)
}

// A card's label and its one line under it, lit on hover when it acts.
@(private = "file")
draw_card :: proc(u: ^ui.Ui, b: Limbo_Box, label, note: string, enabled, primary, hovered: bool) {
	fill, border, label_color, note_color := ui.CONTROL, ui.BORDER_HOT, ui.TEXT, ui.MUTED
	switch {
	case !enabled:
		fill, border, label_color, note_color = {24, 28, 38, 220}, ui.DISABLED_EDGE, ui.FAINT, ui.FAINT
	case primary:
		fill, border, label_color, note_color = ui.ACCENT, ui.ACCENT_HOT, ui.TEXT, ui.with_alpha(ui.TEXT, 225)
		if hovered do fill, border = ui.ACCENT_HOT, {255, 208, 158, 255}
	case hovered:
		fill, border, label_color, note_color = ui.CONTROL_HOT, ui.ACCENT, ui.ACCENT_HOT, ui.TEXT
	}
	ui.box(u, b.x, b.y, b.w, b.h, fill, border)
	ui.write(u, ui.BOLD, label, {b.x + 12, b.y + 6}, label_color)
	write_fit(u, ui.TINY, note, b.x + 12, b.y + 24, b.w - 24, note_color)
}

@(private = "file")
draw_button :: proc(u: ^ui.Ui, b: Limbo_Box, label: string, primary, enabled, hovered: bool) {
	fill, border, text := ui.CONTROL, ui.BORDER_HOT, ui.TEXT
	switch {
	case !enabled:
		fill, border, text = {30, 34, 44, 255}, ui.DISABLED_EDGE, ui.FAINT
	case primary:
		fill, border, text = ui.ACCENT, ui.ACCENT_HOT, ui.TEXT
		if hovered do fill, border, text = ui.ACCENT_HOT, {255, 208, 158, 255}, {255, 255, 255, 255}
	case hovered:
		fill, border, text = ui.CONTROL_HOT, ui.ACCENT, ui.ACCENT_HOT
	}
	ui.box(u, b.x, b.y, b.w, b.h, fill, border)
	write_mid(u, ui.BOLD, label, b.x + b.w / 2, b.y + (b.h - ui.height_of(u, ui.BOLD)) / 2, text)
}

// The popup over `u`'s view; `mouse` is in the view's units.
limbo_draw :: proc(u: ^ui.Ui, m: ^Limbo_Model, l: ^Limbo_Layout, mouse: rl.Vector2) {
	// The popup's boxes and backdrop aren't premultiplied and are wound either way: reset
	// what the screen under it (the HUD's last picture, the world) left GL in.
	rl.EndBlendMode()
	rlgl.DisableBackfaceCulling()
	defer rlgl.EnableBackfaceCulling()
	ui.rect(u, 0, 0, u.width, ui.VIEW_HEIGHT, {0, 0, 0, 170})
	ui.rrect(u, l.x + 4, l.y + 6, l.w, l.h, ui.RADIUS + 2, {0, 0, 0, 120})
	ui.box(u, l.x, l.y, l.w, l.h, {8, 10, 17, 248}, ui.BORDER_HOT)

	if m.accepting {
		draw_accept(u, m, l, mouse)
		return
	}

	ui.write(u, ui.SECTION, "PUBLIC GATHER QUEUE · LIMBO", {l.x + 20, l.y + 14}, ui.ACCENT)
	write_right(u, ui.BOLD, fmt.tprintf("%d/6", m.count), l.x + l.w - 20, l.y + 13, ui.TEXT)
	write_fit(u, ui.TINY, fmt.tprintf("%d left · the gather starts when six players are ready.", m.left), l.x + 20, l.y + 40, l.w - 40, ui.MUTED)

	ui.write(u, ui.TINY, "IN QUEUE", {l.x + 20, l.names_y - 18}, ui.FAINT)
	for i in 0 ..< network.GATHER_ROSTER_MAX {
		col, row := i % 2, i / 2
		row_x := l.x + 20 + f32(col) * (l.names_col_w + 12)
		row_y := l.names_y + f32(row) * 18
		name := m.names[i] if i < m.name_count else ""
		if name == "" {
			ui.write(u, ui.BODY, "-", {row_x + 16, row_y}, ui.FAINT)
			continue
		}
		ui.write(u, ui.TINY, fmt.tprintf("%d", i + 1), {row_x + 2, row_y + 2}, ui.ACCENT)
		write_fit(u, ui.BODY, name, row_x + 16, row_y, l.names_col_w - 16, ui.TEXT)
	}

	ui.write(u, ui.TINY, "WHAT DO YOU WANT TO DO?", {l.x + 20, l.choices_y}, ui.FAINT)
	draw_card(u, l.wait, "WAIT & MINIMIZE TO WIDGET", m.wait_note, true, true, inside(mouse, l.wait))
	for i in 0 ..< min(m.game_count, LIMBO_MAX_GAMES) {
		g := m.games[i]
		draw_card(u, l.games[i], g.label, g.note, g.enabled, false, g.enabled && inside(mouse, l.games[i]))
	}
	write_fit(u, ui.TINY, m.dismiss_note, l.x + 20, l.dismiss_note_y, l.w - 40, ui.FAINT)
	draw_button(u, l.dismiss, "NOT NOW", false, true, inside(mouse, l.dismiss))
}

// The ACCEPT fallback while the hub waits for the map: the same six-name window the
// match shows (match/gather.odin), in the popup's panel.
@(private = "file")
draw_accept :: proc(u: ^ui.Ui, m: ^Limbo_Model, l: ^Limbo_Layout, mouse: rl.Vector2) {
	ui.write(u, ui.SECTION, "GATHER READY", {l.x + 20, l.y + 12}, ui.ACCENT)
	timer := fmt.tprintf("0:%02d", m.accept_seconds)
	write_right(u, ui.BOLD, timer, l.x + l.w - 20, l.y + 10, ui.WARN if m.accept_seconds <= 5 else ui.TEXT)
	write_mid_fit(u, ui.BODY, "All six must accept to start; DECLINE leaves the queue.", l.x + l.w / 2, l.y + 38, l.w - 28, ui.MUTED)
	for i in 0 ..< network.GATHER_ROSTER_MAX {
		name := m.names[i] if i < m.name_count else ""
		if name == "" do continue
		row_y := l.y + 62 + f32(i) * 19
		fill := rl.Color{17, 21, 31, 240}
		border, text_color := ui.BORDER, ui.TEXT
		if m.accept_flags[i] {
			fill = {63, 129, 91, 240}
			border = {63, 129, 91, 255}
		}
		ui.box(u, l.x + 20, row_y, l.w - 40, 18, fill, border)
		write_mid_fit(u, ui.BODY, name, l.x + l.w / 2, row_y + 2, l.w - 52, text_color)
	}
	status := fmt.tprintf("ACCEPTED %d/6", int(m.accept_count))
	write_mid(u, ui.TINY, status, l.x + l.w / 2, l.y + 180, ui.TEXT if m.accept_ready else ui.MUTED)
	draw_button(u, l.accept, "ACCEPTED" if m.accept_ready else "ACCEPT", false, !m.accept_ready, !m.accept_ready && inside(mouse, l.accept))
	draw_button(u, l.decline, "DECLINE", false, true, inside(mouse, l.decline))
}
