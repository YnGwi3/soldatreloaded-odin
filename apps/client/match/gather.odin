package match

import "core:fmt"
import "core:strings"

import rl "vendor:raylib"
import rlgl "vendor:raylib/rlgl"

import sim "../../../core/game"
import net "../../../core/network"
import res "../../../core/resources"
import "../../../core/utils"
import "../draw"
import "../hud"
import "../online"
import "../ui"

// The gather panels, drawn over the HUD while connected to a gather server: the queue,
// the team map vote, the series score, the Honour screen and (at the end) the stats.
// They are deliberately plain panels rather than HUD menus: the map vote and the Honour
// picks are things every player has to find at once, and their targets are clickable
// wherever the cursor is.
//
//   match/gather.odin   this: the panel, its hit boxes and the clicks that send actions

GATHER_PANEL_H :: f32(ui.VIEW_HEIGHT)
GATHER_VIEW_Y :: f32(480)

GATHER_BLUE :: rl.Color{84, 150, 255, 255}

GATHER_DM_BUTTON_W :: 136

HONOUR_MODE_HONOUR_W :: f32(112)
HONOUR_MODE_DISHONOUR_W :: f32(132)
HONOUR_READY_W :: f32(172)
HONOUR_CONTROLS_Y :: f32(398)
HONOUR_CONTROLS_H :: f32(32)
HONOUR_CARDS_TOP :: f32(68)
HONOUR_CARDS_BOTTOM :: f32(386)
HONOUR_CARD_GAP :: f32(12)
HONOUR_MAX_CARD_W :: f32(230)

// A deathmatch is played while the gather stays idle: its map is a deathmatch and its
// round is running (or standing at the end). A paused round is the waiting room, where
// the queue panel is still shown.
gather_dm_active :: proc(match: ^Match) -> bool {
	if match.game == nil || match.game.settings.mode != .Deathmatch do return false
	_, playing := match.game.round.phase.(sim.Playing)
	_, ended := match.game.round.phase.(sim.Ended)
	return playing || ended
}

// Whether a gather server's own screens own the match: the queue, the vote or the
// result. A deathmatch round played while the gather is idle is ordinary play, so its
// weapons menu and HUD work as on any server.
gather_waiting_for_play :: proc(match: ^Match) -> bool {
	if match.mode != .Online || match.line == nil || !match.line.gather_known do return false
	if match.line.gather.phase == .Playing do return false
	if match.line.gather.phase == .Idle && gather_dm_active(match) do return false
	return true
}

gather_map_title :: proc(name: string) -> string {
	return name[4:] if strings.has_prefix(name, "ctf_") else name
}

gather_team_name :: proc(side: net.Gather_Side) -> string {
	switch side {
	case .Alpha: return "ALPHA"
	case .Bravo: return "BRAVO"
	case .Draw:  return "DRAW"
	case .None:  return ""
	}
	return ""
}

gather_side_color :: proc(side: net.Gather_Side) -> rl.Color {
	switch side {
	case .Alpha: return ui.ACCENT
	case .Bravo: return GATHER_BLUE
	case .Draw:  return ui.WARN
	case .None:  return ui.MUTED
	}
	return ui.MUTED
}

@(private = "file")
gather_text_mid :: proc(u: ^ui.Ui, style: ui.Style, text: string, cx, y: f32, color: rl.Color) {
	ui.write(u, style, text, {cx - ui.width_of(u, style, text) / 2, y}, color)
}

@(private = "file")
gather_text_right :: proc(u: ^ui.Ui, style: ui.Style, text: string, right, y: f32, color: rl.Color) {
	ui.write(u, style, text, {right - ui.width_of(u, style, text), y}, color)
}

@(private = "file")
gather_panel_box :: proc(u: ^ui.Ui, x, y, w, h: f32) {
	ui.box(u, x, y, w, h, {10, 13, 21, 238}, ui.BORDER_HOT)
}

@(private = "file")
gather_button_style :: proc(u: ^ui.Ui, x, y, w, h: f32, label: string, primary, chosen, enabled: bool) {
	fill, border, text := ui.CONTROL, ui.BORDER_HOT, ui.TEXT
	if chosen {
		fill, border, text = ui.ACCENT_SOFT, ui.ACCENT, ui.TEXT
	} else if !enabled {
		fill, border, text = ui.DISABLED, ui.DISABLED_EDGE, ui.FAINT
	} else if primary {
		fill, border = ui.ACCENT, ui.ACCENT
	}
	ui.box(u, x, y, w, h, fill, border)
	cy := y + (h - ui.height_of(u, ui.BOLD)) / 2
	gather_text_mid(u, ui.BOLD, label, x + w / 2, cy, ui.TEXT if primary else text)
}

@(private = "file")
gather_honour_mode_button :: proc(u: ^ui.Ui, x, y, w, h: f32, label: string, active, enabled, hovered: bool, color: rl.Color) {
	fill, border, text := ui.CONTROL, ui.BORDER_HOT, ui.TEXT
	if active {
		fill = {color.r, color.g, color.b, 48}
		border = color
	} else if !enabled {
		fill, border, text = ui.DISABLED, ui.DISABLED_EDGE, ui.FAINT
	} else if hovered {
		fill, border = ui.CONTROL_HOT, ui.BORDER_HOT
	}
	ui.box(u, x, y, w, h, fill, border)
	cy := y + (h - ui.height_of(u, ui.BOLD)) / 2
	gather_text_mid(u, ui.BOLD, label, x + w / 2, cy, text)
}

// `text` cut to fit `width` in `style`, "..." where it was cut.
@(private = "file")
gather_fit :: proc(u: ^ui.Ui, style: ui.Style, text: string, width: f32) -> string {
	if ui.width_of(u, style, text) <= width do return text
	for n := len(text); n > 0; n -= 1 {
		cut := strings.concatenate({text[:n], "..."}, context.temp_allocator)
		if ui.width_of(u, style, cut) <= width do return cut
	}
	return "..."
}

@(private = "file")
gather_text_mid_fit :: proc(u: ^ui.Ui, style: ui.Style, text: string, cx, y, width: f32, color: rl.Color) {
	fitted := gather_fit(u, style, text, width)
	ui.write(u, style, fitted, {cx - ui.width_of(u, style, fitted) / 2, y}, color)
}

// ---------------------------------------------------------------------------------
// Geometry, shared by drawing and clicks (all in HUD units)

gather_queue_rect :: proc(view_w: f32) -> (x, y, w, h: f32) {
	w = clamp(view_w - 140, 420, 500)
	x = (view_w - w) / 2
	y, h = 64, 144
	return
}

// What the queue's buttons offer: leave it, or start/join a queue of a kind. Whose turn
// it is to choose is the state's: an empty queue offers every kind this player may start;
// a queue with someone in it offers only its own kind.
Queue_Option :: enum {
	Leave,
	Open,
	Clan,
	Friends,
}

Queue_Bar :: struct {
	options:  [3]Queue_Option,
	count:    int,
	enabled:  bool, // this player may act on them: leave always; join when eligible
	queued:   bool,
	empty:    bool,
	eligible: bool,
}

gather_queue_bar :: proc(state: ^net.Msg_Gather_State) -> (bar: Queue_Bar) {
	bar.queued = state.queued
	bar.empty = state.queue_count == 0
	bar.eligible = state.queue_eligible
	if state.queued {
		bar.options[0] = .Leave
		bar.count = 1
		bar.enabled = true
		return
	}
	if state.queue_count == 0 {
		bar.options[bar.count] = .Open
		bar.count += 1
		if state.can_clan_queue {
			bar.options[bar.count] = .Clan
			bar.count += 1
		}
		if state.can_friend_queue {
			bar.options[bar.count] = .Friends
			bar.count += 1
		}
		bar.enabled = state.queue_eligible
		return
	}
	bar.count = 1
	switch state.queue_kind {
	case .Open:    bar.options[0] = .Open
	case .Clan:    bar.options[0] = .Clan
	case .Friends: bar.options[0] = .Friends
	}
	bar.enabled = state.queue_eligible
	return
}

gather_queue_choice_rect :: proc(view_w: f32, index, count: int) -> (x, y, w, h: f32) {
	px, py, pw, _ := gather_queue_rect(view_w)
	inner_x, inner_w := px + 14, pw - 28
	gap := f32(8)
	cw: f32
	switch {
	case count <= 1: cw = min(inner_w, 220)
	case count == 2: cw = min((inner_w - gap) / 2, 220)
	case:            cw = (inner_w - gap * f32(count - 1)) / f32(count)
	}
	total := f32(count) * cw + gap * f32(max(count - 1, 0))
	x = inner_x + (inner_w - total) / 2 + f32(index) * (cw + gap)
	y, w, h = py + 66, cw, 26
	return
}

gather_queue_dm_button_rect :: proc(view_w: f32) -> (x, y, w, h: f32) {
	px, py, pw, _ := gather_queue_rect(view_w)
	return px + pw - 14 - GATHER_DM_BUTTON_W, py + 109, GATHER_DM_BUTTON_W, 24
}

gather_queue_mode_text :: proc(state: ^net.Msg_Gather_State) -> string {
	switch state.queue_kind {
	case .Open:
		return "Open queue"
	case .Clan:
		clan := utils.short_string_text(&state.queue_clan)
		return fmt.tprintf("Clan queue · %s", clan) if clan != "" else "Clan queue"
	case .Friends:
		host := utils.short_string_text(&state.queue_host)
		return fmt.tprintf("Friend queue · host %s", host) if host != "" else "Friend queue"
	}
	return "Open queue"
}

gather_queue_mode_line :: proc(state: ^net.Msg_Gather_State) -> string {
	mode := gather_queue_mode_text(state)
	if state.queued do return fmt.tprintf("Queue mode: %s", mode)
	if state.queue_count == 0 {
		if state.queue_eligible do return fmt.tprintf("Queue mode: %s  ·  pick a kind to start", mode)
		return fmt.tprintf("Queue mode: %s  ·  not eligible", mode)
	}
	if state.queue_eligible do return fmt.tprintf("Queue mode: %s  ·  you can join", mode)
	return fmt.tprintf("Queue mode: %s  ·  not eligible", mode)
}

gather_queue_option_caption :: proc(opt: Queue_Option, bar: Queue_Bar) -> string {
	switch opt {
	case .Leave: return "LEAVE QUEUE"
	case .Open:
		return "QUEUE NOT OPEN TO YOU" if !bar.enabled && !bar.empty else "JOIN OPEN QUEUE"
	case .Clan:
		return "CLAN QUEUE ONLY" if !bar.enabled && !bar.empty else "JOIN CLAN QUEUE"
	case .Friends:
		return "FRIEND QUEUE ONLY" if !bar.enabled && !bar.empty else "JOIN FRIEND QUEUE"
	}
	return ""
}

gather_queue_option_action :: proc(opt: Queue_Option) -> net.Gather_Action {
	switch opt {
	case .Leave:   return .Leave_Queue
	case .Open:    return .Join_Queue
	case .Clan:    return .Join_Clan_Queue
	case .Friends: return .Join_Friend_Queue
	}
	return .Join_Queue
}

gather_margin :: proc(view_w: f32) -> f32 {
	return clamp(view_w * 0.03, 16, 32)
}

Honour_Grid :: struct {
	x, y, w, h:           f32, // the cards' region
	card_w, card_h, gap:  f32,
	columns, rows, count: int,
}

// The Honour screen's cards: the five other players in one row across the screen; a
// spectator, who has no card of their own, sees the six in two rows of three. Every card
// is the same width, centered in its row.
gather_honour_grid :: proc(view_w: f32, count: int) -> (g: Honour_Grid) {
	m := gather_margin(view_w)
	g = {
		x       = m,
		y       = HONOUR_CARDS_TOP,
		w       = view_w - 2 * m,
		h       = HONOUR_CARDS_BOTTOM - HONOUR_CARDS_TOP,
		gap     = HONOUR_CARD_GAP,
		count   = count,
	}
	if count <= 0 do return
	g.columns = count if count <= 5 else 3
	g.rows = (count + g.columns - 1) / g.columns
	g.card_w = min((g.w - g.gap * f32(g.columns - 1)) / f32(g.columns), HONOUR_MAX_CARD_W)
	g.card_h = (g.h - g.gap * f32(g.rows - 1)) / f32(g.rows)
	return
}

gather_honour_card_rect :: proc(view_w: f32, count, index: int) -> (x, y, w, h: f32) {
	if count <= 0 || index < 0 || index >= count do return
	g := gather_honour_grid(view_w, count)
	col := index %% g.columns
	row := index / g.columns
	row_count := min(g.columns, count - row * g.columns)
	row_w := f32(row_count) * g.card_w + f32(row_count - 1) * g.gap
	row_x := g.x + (g.w - row_w) / 2
	x = row_x + f32(col) * (g.card_w + g.gap)
	y = g.y + f32(row) * (g.card_h + g.gap)
	w, h = g.card_w, g.card_h
	return
}

gather_honour_mode_rect :: proc(view_w: f32, dishonour: bool) -> (x, y, w, h: f32) {
	m := gather_margin(view_w)
	if dishonour {
		x = m + HONOUR_MODE_HONOUR_W + 8
		w = HONOUR_MODE_DISHONOUR_W
	} else {
		x = m
		w = HONOUR_MODE_HONOUR_W
	}
	y, h = HONOUR_CONTROLS_Y, HONOUR_CONTROLS_H
	return
}

gather_honour_ready_rect :: proc(view_w: f32) -> (x, y, w, h: f32) {
	x = view_w - gather_margin(view_w) - HONOUR_READY_W
	y, h = HONOUR_CONTROLS_Y, HONOUR_CONTROLS_H
	w = HONOUR_READY_W
	return
}

// The roster's entries as cards, the player's own slot left out: a participant sees the
// other five; a spectator, with no entry in the roster, sees all of them.
Gather_Cards :: struct {
	count: int,
	index: [net.GATHER_ROSTER_MAX]int, // into state.roster
}

gather_honour_cards :: proc(state: ^net.Msg_Gather_State, my_slot: u8) -> (cards: Gather_Cards) {
	for i in 0 ..< int(state.roster_count) {
		if state.roster[i].slot == my_slot do continue
		cards.index[cards.count] = i
		cards.count += 1
	}
	return
}

gather_participating :: proc(state: ^net.Msg_Gather_State) -> bool {
	return state.my_team == .Alpha || state.my_team == .Bravo
}

gather_pick_name :: proc(state: ^net.Msg_Gather_State, pick: u8) -> string {
	if pick == net.GATHER_HONOUR_NONE do return "None"
	for i in 0 ..< int(state.roster_count) {
		if state.roster[i].slot == pick do return utils.short_string_text(&state.roster[i].name)
	}
	return "—"
}

gather_vote_rect :: proc(view_w: f32) -> (x, y, w, h: f32) {
	w = clamp(view_w - 110, 390, 520)
	x = (view_w - w) / 2
	y, h = 54, 270
	return
}

gather_vote_button_rect :: proc(view_w: f32, index: int) -> (x, y, w, h: f32) {
	px, py, pw, _ := gather_vote_rect(view_w)
	colw := (pw - 36) / 2
	x = px + 12 + f32(index %% 2) * (colw + 12)
	y = py + 86 + f32(index / 2) * 34
	w, h = colw, 26
	return
}

gather_between_rect :: proc(view_w: f32) -> (x, y, w, h: f32) {
	w, h = 360, 84
	x, y = (view_w - w) / 2, 86
	return
}

@(private = "file")
gather_inside :: proc(point: [2]f32, x, y, w, h: f32) -> bool {
	return point.x >= x && point.x < x + w && point.y >= y && point.y < y + h
}

// ---------------------------------------------------------------------------------
// Clicks

// Called after the frame's keys are gathered; only the queue and map-vote panels have
// targets. While a map is played the panel is a scoreboard, so it never takes a click.
gather_panel_input :: proc(match: ^Match) {
	if match.mode != .Online || match.line == nil || !match.line.gather_known do return
	// The full-screen Honour and stats screens cover the HUD: close the round-end
	// scoreboard and stats under them so their controls take no clicks meant for the
	// cards.
	if match.line.gather.phase == .Honour || match.line.gather.phase == .Results {
		match.hud.scoreboard = false
		match.hud.stats = false
	}
	// Each gather's Honour screen starts on the honour pick.
	if match.line.gather.phase != .Honour do match.gather_honour_mode = .Honour
	// The ordinary team menu has no meaning on a gather server; close it if the first
	// tick after joining opened it before the gather state arrived.
	if .Team in match.hud.menus.open do hud.menus_show(&match.hud.menus, .Team, false)
	if gather_waiting_for_play(match) && .Weapons in match.hud.menus.open do hud.menus_show(&match.hud.menus, .Weapons, false)
	if !rl.IsMouseButtonPressed(.LEFT) || match.input.clicked do return
	if match.settings || hud.menus_any_open(&match.hud.menus) do return
	state := match.line.gather
	point := match.input.cursor
	view_w := match.camera.view.x
	switch state.phase {
	case .Idle:
		if gather_dm_active(match) do return // the queue panel is put away during the round
		bar := gather_queue_bar(&state)
		for i in 0 ..< bar.count {
			x, y, w, h := gather_queue_choice_rect(view_w, i, bar.count)
			if !gather_inside(point, x, y, w, h) do continue
			if bar.enabled do online.line_gather_action(match.line, gather_queue_option_action(bar.options[i]))
			return
		}
		xd, yd, wd, hd := gather_queue_dm_button_rect(view_w)
		if gather_inside(point, xd, yd, wd, hd) {
			if state.dm_joined {
				online.line_gather_action(match.line, .Leave_Deathmatch)
			} else {
				online.line_gather_action(match.line, .Join_Deathmatch)
			}
			return
		}
	case .Vote:
		if state.my_team != state.vote_team do return
		for i in 0 ..< net.GATHER_POOL_MAX {
			if state.candidates & (u16(1) << uint(i)) == 0 do continue
			x, y, w, h := gather_vote_button_rect(view_w, i)
			if gather_inside(point, x, y, w, h) {
				online.line_gather_action(match.line, .Vote, u8(i))
				return
			}
		}
	case .Honour:
		gather_honour_input(match, &state, point, view_w)
	case .Playing, .Between, .Results:
	}
}

// A click on the Honour screen: the mode toggle, the ready button, or a card. Only a
// player in the gather whose picks are not locked in can act; a spectator only watches.
@(private = "file")
gather_honour_input :: proc(match: ^Match, state: ^net.Msg_Gather_State, point: [2]f32, view_w: f32) {
	if !gather_participating(state) || state.honour_ready do return
	x, y, w, h := gather_honour_mode_rect(view_w, false)
	if gather_inside(point, x, y, w, h) {
		match.gather_honour_mode = .Honour
		return
	}
	x, y, w, h = gather_honour_mode_rect(view_w, true)
	if gather_inside(point, x, y, w, h) {
		match.gather_honour_mode = .Dishonour
		return
	}
	x, y, w, h = gather_honour_ready_rect(view_w)
	if gather_inside(point, x, y, w, h) {
		online.line_gather_action(match.line, .Honour_Ready)
		return
	}
	cards := gather_honour_cards(state, u8(match.me))
	for i in 0 ..< cards.count {
		x, y, w, h = gather_honour_card_rect(view_w, cards.count, i)
		if !gather_inside(point, x, y, w, h) do continue
		entry := state.roster[cards.index[i]]
		switch match.gather_honour_mode {
		case .Honour:
			if state.honour_pick == entry.slot {
				online.line_gather_action(match.line, .Honour, target = net.GATHER_HONOUR_NONE)
			} else {
				online.line_gather_action(match.line, .Honour, target = entry.slot)
			}
		case .Dishonour:
			if state.dishonour_pick == entry.slot {
				online.line_gather_action(match.line, .Dishonour, target = net.GATHER_HONOUR_NONE)
			} else {
				online.line_gather_action(match.line, .Dishonour, target = entry.slot)
			}
		}
		return
	}
}

// ---------------------------------------------------------------------------------
// Drawing

gather_panel_draw :: proc(match: ^Match, u: ^ui.Ui) {
	if match.mode != .Online || match.line == nil || !match.line.gather_known do return
	if .Escape in match.hud.menus.open do return
	state := match.line.gather
	view_w := u.width
	switch state.phase {
	case .Idle:
		if gather_dm_active(match) {
			gather_draw_dm_hint(match, u, view_w, &state)
		} else {
			gather_draw_queue(match, u, view_w)
		}
	case .Vote:
		gather_draw_vote(match, u, view_w)
	case .Playing:
		gather_draw_playing(u, view_w, state)
	case .Between:
		gather_draw_between(match, u, view_w)
	case .Honour:
		gather_draw_honour(match, u, &state)
	case .Results:
		gather_draw_stats(match, u, &state)
	}
}

@(private = "file")
gather_dm_status :: proc(state: ^net.Msg_Gather_State) -> string {
	count := int(state.dm_count)
	players := fmt.tprintf("%d player%s", count, "" if count == 1 else "s")
	map_name := gather_map_title(utils.short_string_text(&state.dm_map))
	if map_name != "" do return fmt.tprintf("Deathmatch: %s · %s", players, map_name)
	return fmt.tprintf("Deathmatch: %s", players)
}

@(private = "file")
gather_draw_queue :: proc(match: ^Match, u: ^ui.Ui, view_w: f32) {
	state := match.line.gather
	x, y, w, h := gather_queue_rect(view_w)
	gather_panel_box(u, x, y, w, h)
	ui.write(u, ui.SECTION, "GATHER QUEUE", {x + 14, y + 10}, ui.ACCENT)
	line: string
	if state.queued {
		line = fmt.tprintf("You are queued. %d/6 players are waiting.", state.queue_count)
	} else if state.queue_count == 0 {
		line = "Queue is empty. Six signed-in players start a gather."
	} else {
		line = fmt.tprintf("%d/6 players are waiting for a gather.", state.queue_count)
	}
	ui.write(u, ui.BODY, gather_fit(u, ui.BODY, line, w - 28), {x + 14, y + 28}, ui.TEXT)

	// The queue's mode and whether this player may join it, as the server says.
	mode_line := gather_queue_mode_line(&state)
	mode_color := ui.ACCENT if state.queued else ui.WARN if !state.queue_eligible else ui.MUTED
	ui.write(u, ui.BODY, gather_fit(u, ui.BODY, mode_line, w - 28), {x + 14, y + 46}, mode_color)

	// Choose a queue when the queue is empty, join the one already running, or leave it.
	bar := gather_queue_bar(&state)
	for i in 0 ..< bar.count {
		bx, by, bw, bh := gather_queue_choice_rect(view_w, i, bar.count)
		opt := bar.options[i]
		primary := opt != .Leave && bar.enabled
		gather_button_style(u, bx, by, bw, bh, gather_queue_option_caption(opt, bar), primary, false, bar.enabled)
	}

	// The waiting-room deathmatch, below the queue: the count and map, and its toggle.
	ui.rule(u, x + 14, x + w - 14, y + 101, ui.LINE)
	xd, yd, wd, hd := gather_queue_dm_button_rect(view_w)
	dm_text := gather_dm_status(&state)
	ui.write(u, ui.BODY, gather_fit(u, ui.BODY, dm_text, xd - 10 - (x + 14)), {x + 14, yd + (hd - ui.height_of(u, ui.BODY)) / 2}, ui.ACCENT if state.dm_joined else ui.TEXT)
	gather_button_style(u, xd, yd, wd, hd, "LEAVE DEATHMATCH" if state.dm_joined else "JOIN DEATHMATCH", !state.dm_joined, state.dm_joined, true)
}

// Small and out of the way while a deathmatch round is played: the HUD is the game's.
@(private = "file")
gather_draw_dm_hint :: proc(match: ^Match, u: ^ui.Ui, view_w: f32, state: ^net.Msg_Gather_State) {
	map_name := gather_map_title(utils.short_string_text(&state.dm_map))
	if map_name == "" do map_name = gather_map_title(utils.short_string_text(&match.line.map_name))
	text := "DEATHMATCH"
	if map_name != "" && state.dm_count > 0 {
		text = fmt.tprintf("DEATHMATCH  ·  %s  ·  %d PLAYERS", map_name, state.dm_count)
	} else if map_name != "" {
		text = fmt.tprintf("DEATHMATCH  ·  %s", map_name)
	}
	w := min(max(ui.width_of(u, ui.BOLD, text) + 28, 220), view_w - 40)
	x, y := (view_w - w) / 2, f32(8)
	ui.box(u, x, y, w, 24, {10, 13, 21, 205}, ui.BORDER)
	gather_text_mid(u, ui.BOLD, text, view_w / 2, y + (24 - ui.height_of(u, ui.BOLD)) / 2, ui.TEXT)
}

@(private = "file")
gather_draw_vote :: proc(match: ^Match, u: ^ui.Ui, view_w: f32) {
	state := match.line.gather
	x, y, w, h := gather_vote_rect(view_w)
	gather_panel_box(u, x, y, w, h)
	team := gather_team_name(state.vote_team)
	title := fmt.tprintf("%s VOTES ON MAP %d", team, state.map_number)
	ui.write(u, ui.SECTION, title, {x + 14, y + 12}, gather_side_color(state.vote_team))
	timer := fmt.tprintf("0:%02d", state.vote_seconds)
	gather_text_right(u, ui.BOLD, timer, x + w - 14, y + 10, ui.WARN if state.vote_seconds <= 10 else ui.TEXT)
	eligible := state.my_team == state.vote_team
	if eligible {
		ui.write(u, ui.BODY, "Pick a map. You can change your vote until the timer ends.", {x + 14, y + 35}, ui.MUTED)
	} else {
		ui.write(u, ui.BODY, fmt.tprintf("%s is choosing its map. You can follow the count.", team), {x + 14, y + 35}, ui.MUTED)
	}
	// A compact explanation of the tie rule, beneath the list.
	ui.write(u, ui.TINY, "Most votes wins. The team captain breaks a tie.", {x + 14, y + h - 22}, ui.FAINT)
	for i in 0 ..< net.GATHER_POOL_MAX {
		if state.candidates & (u16(1) << uint(i)) == 0 do continue
		bx, by, bw, bh := gather_vote_button_rect(view_w, i)
		chosen := int(state.my_vote) == i + 1
		fill, border := ui.CONTROL, ui.BORDER
		if chosen {
			fill, border = ui.ACCENT_SOFT, ui.ACCENT
		} else if eligible {
			border = ui.BORDER_HOT
		}
		ui.box(u, bx, by, bw, bh, fill, border)
		name := ""
		if i < int(match.line.gather_pool.count) {
			name = gather_map_title(utils.short_string_text(&match.line.gather_pool.maps[i]))
		}
		ui.write(u, ui.BOLD, name, {bx + 9, by + (bh - ui.height_of(u, ui.BOLD)) / 2}, ui.TEXT if eligible else ui.MUTED)
		votes := state.votes[i]
		vote_text := fmt.tprintf("%d", votes)
		gather_text_right(u, ui.BODY, vote_text, bx + bw - 9, by + (bh - ui.height_of(u, ui.BODY)) / 2, ui.TEXT if votes > 0 else ui.FAINT)
	}
}

@(private = "file")
gather_draw_playing :: proc(u: ^ui.Ui, view_w: f32, state: net.Msg_Gather_State) {
	text := fmt.tprintf("GATHER #%d  ·  MAP %d  ·  ALPHA %d - %d BRAVO", state.match_id, max(state.map_number, u8(1)), state.alpha_wins, state.bravo_wins)
	w := min(max(ui.width_of(u, ui.BOLD, text) + 28, 280), view_w - 40)
	x, y := (view_w - w) / 2, f32(8)
	ui.box(u, x, y, w, 24, {10, 13, 21, 205}, ui.BORDER)
	gather_text_mid(u, ui.BOLD, text, view_w / 2, y + (24 - ui.height_of(u, ui.BOLD)) / 2, ui.TEXT)
}

@(private = "file")
gather_draw_between :: proc(match: ^Match, u: ^ui.Ui, view_w: f32) {
	state := match.line.gather
	x, y, w, h := gather_between_rect(view_w)
	gather_panel_box(u, x, y, w, h)
	gather_text_mid(u, ui.SECTION, fmt.tprintf("DECIDER  ·  STARTS IN %d", state.vote_seconds), view_w / 2, y + 12, ui.WARN)
	name := "—"
	if state.map_number >= 1 && state.map_number <= 3 {
		name = gather_map_title(utils.short_string_text(&state.map_names[state.map_number - 1]))
	}
	gather_text_mid(u, ui.BOLD, name, view_w / 2, y + 34, ui.TEXT)
	gather_text_mid(u, ui.BODY, "Random, from the maps neither team picked.", view_w / 2, y + 58, ui.MUTED)
}

// ---------------------------------------------------------------------------------
// Honour: the five other players' cards, with their gosteks, and the picks.

@(private = "file")
gather_fallback_look :: proc(match: ^Match) -> sim.Look {
	p := &match.config.player
	return {
		gostek      = p.gostek,
		shirt       = p.shirt,
		pants       = p.pants,
		skin        = p.skin,
		hair        = p.hair,
		jet         = p.jet,
		hair_style  = p.hair_style,
		hair_custom = p.hair_custom,
		head_style  = p.head_style,
		chain_style = p.chain_style,
		eyewear     = p.eyewear,
	}
}

// A card's soldier: the player's own look and weapons from the last map's world, or the
// local player's look with empty hands if that slot isn't in the world any more.
@(private = "file")
gather_card_dress :: proc(match: ^Match, slot: u8) -> (dress: draw.Dress, weapon: res.Weapon) {
	dress = {
		look          = gather_fallback_look(match),
		primary       = .Punch,
		secondary     = .Punch,
		grenade_color = match.config.graphics.grenade_color,
	}
	if int(slot) < sim.MAX_PLAYERS {
		soldier := &match.game.world.soldiers[slot]
		if soldier.active {
			dress.look = soldier.player.look
			primary := soldier.loadout.primary
			secondary := soldier.loadout.secondary
			if primary == .Punch && secondary == .Punch {
				// nothing chosen for the spawn: whatever the hands last held
				primary = soldier.arsenal.primary.weapon
				secondary = soldier.arsenal.secondary.weapon
			}
			if primary == .Punch && secondary != .Punch {
				primary, secondary = secondary, .Punch // no primary picked: show the one in hand
			}
			dress.primary = primary
			dress.secondary = secondary
		}
	}
	weapon = dress.primary
	return
}

@(private = "file")
gather_weapon_name :: proc(match: ^Match, weapon: res.Weapon) -> string {
	name := match.game.resources.weapons[weapon].name
	return name if name != "" else "—"
}

@(private = "file")
gather_draw_pointer :: proc(match: ^Match, u: ^ui.Ui) {
	c := &match.config.graphics
	hud.pointer_draw(u, &match.hud.art, match.input.cursor, rl.Color(c.cursor_color), f32(clamp(c.cursor_size, 50, 200)) / 100)
}

@(private = "file")
gather_draw_honour_card :: proc(
	match: ^Match,
	u: ^ui.Ui,
	state: ^net.Msg_Gather_State,
	entry: ^net.Gather_Roster_Entry,
	x, y, w, h: f32,
	point: [2]f32,
	clickable: bool,
) {
	honoured := state.honour_pick == entry.slot
	dishonoured := state.dishonour_pick == entry.slot
	hover := clickable && gather_inside(point, x, y, w, h)
	border := ui.BORDER_HOT
	fill := rl.Color{15, 19, 29, 255}
	if honoured {
		border = ui.ACCENT
		fill = {38, 25, 20, 255}
	} else if dishonoured {
		border = ui.BAD
		fill = {38, 19, 21, 255}
	} else if hover {
		border = rl.Color{255, 255, 255, 96}
		fill = {21, 26, 39, 255}
	}
	ui.box(u, x, y, w, h, fill, border)

	pad := f32(8)
	inner := w - 2 * pad
	if team := gather_team_name(entry.team); team != "" {
		gather_text_mid(u, ui.TINY, team, x + w / 2, y + 9, gather_side_color(entry.team))
	}
	gather_text_mid_fit(u, ui.BOLD, utils.short_string_text(&entry.name), x + w / 2, y + 21, inner, ui.TEXT)

	// the soldier standing with its weapon, between the name and the weapon's name
	dress, weapon := gather_card_dress(match, entry.slot)
	region_top, region_bottom := y + 40, y + h - 40
	avail_w, avail_h := w - 16, region_bottom - region_top
	if avail_w > 8 && avail_h > 8 && match.honour_previewed && match.honour_preview.animations != nil {
		scale := clamp(min((avail_w - 4) / 30, (avail_h - 6) / 28), 0.8, 7)
		fig_h := 26 * scale
		feet_x := x + w / 2 - 2 * scale
		feet_y := region_top + (avail_h + fig_h) / 2
		// a little ground under it, as on the menu's stand
		ui.rrect(u, x + w / 2 - 5 * scale, feet_y - 1.5 * scale, 10 * scale, 3 * scale, 1.5 * scale, {0, 0, 0, 110})
		at := [2]f32{u.origin.x + feet_x * u.scale, u.origin.y + feet_y * u.scale}
		// the preview resets the modelview: keep the HUD's translate for what follows
		rlgl.PushMatrix()
		draw.draw_preview(&match.honour_preview, dress, at, scale * u.scale)
		rlgl.PopMatrix()
		rlgl.DisableBackfaceCulling() // the overlay's shapes are wound either way
	}
	gather_text_mid_fit(u, ui.TINY, gather_weapon_name(match, weapon), x + w / 2, y + h - 19, inner, ui.MUTED)

	if honoured || dishonoured {
		label := "HONOUR" if honoured else "DISHONOUR"
		color := ui.ACCENT if honoured else ui.BAD
		bw := ui.width_of(u, ui.TINY, label) + 14
		bx, by := x + (w - bw) / 2, y + h - 38
		ui.rrect(u, bx, by, bw, 16, 8, color)
		gather_text_mid(u, ui.TINY, label, x + w / 2, by + (16 - ui.height_of(u, ui.TINY)) / 2, {255, 255, 255, 255})
	}
}

@(private = "file")
gather_draw_honour :: proc(match: ^Match, u: ^ui.Ui, state: ^net.Msg_Gather_State) {
	view_w := u.width
	m := gather_margin(view_w)
	rlgl.DisableBackfaceCulling() // the overlay's shapes are wound either way, as the menu's
	ui.rect(u, 0, 0, view_w, ui.VIEW_HEIGHT, {8, 10, 17, 255}) // the full screen, over the HUD
	ui.write(u, ui.SECTION, fmt.tprintf("GATHER #%d  ·  HONOUR", state.match_id), {m, 12}, ui.ACCENT)
	timer := fmt.tprintf("CLOSES IN  %d:%02d", state.vote_seconds / 60, state.vote_seconds % 60)
	gather_text_right(u, ui.BOLD, timer, view_w - m, 12, ui.WARN if state.vote_seconds <= 10 else ui.TEXT)

	participating := gather_participating(state)
	subtitle: string
	switch {
	case !participating:
		subtitle = "Spectating — the players are choosing who to honour and dishonour."
	case state.honour_ready:
		subtitle = "Ready — waiting for the other players to finish choosing."
	case:
		subtitle = "Pick one player to honour and one to dishonour — both optional. Click a pick again to clear."
	}
	ui.write(u, ui.BODY, gather_fit(u, ui.BODY, subtitle, view_w - 2 * m), {m, 38}, ui.MUTED)

	if !match.honour_previewed {
		draw.preview_load(&match.honour_preview, match.mod)
		match.honour_previewed = true
	}
	point := match.input.cursor
	cards := gather_honour_cards(state, u8(match.me))
	clickable := participating && !state.honour_ready
	for i in 0 ..< cards.count {
		entry := &state.roster[cards.index[i]]
		x, y, w, h := gather_honour_card_rect(view_w, cards.count, i)
		gather_draw_honour_card(match, u, state, entry, x, y, w, h, point, clickable)
	}
	if cards.count == 0 {
		gather_text_mid(u, ui.BOLD, "The roster is on its way...", view_w / 2, HONOUR_CARDS_TOP + 140, ui.MUTED)
	}

	if participating {
		x, y, w, h := gather_honour_mode_rect(view_w, false)
		active := match.gather_honour_mode == .Honour
		hot := clickable && gather_inside(point, x, y, w, h)
		gather_honour_mode_button(u, x, y, w, h, "HONOUR", active, !state.honour_ready, hot, ui.ACCENT)
		x, y, w, h = gather_honour_mode_rect(view_w, true)
		hot = clickable && gather_inside(point, x, y, w, h)
		gather_honour_mode_button(u, x, y, w, h, "DISHONOUR", !active, !state.honour_ready, hot, ui.BAD)
		rx, ry, rw, rh := gather_honour_ready_rect(view_w)
		gather_button_style(u, rx, ry, rw, rh, "WAITING..." if state.honour_ready else "READY", !state.honour_ready, state.honour_ready, !state.honour_ready)
	} else {
		ui.write(u, ui.TINY, "SPECTATING", {m, HONOUR_CONTROLS_Y + 12}, ui.FAINT)
	}

	if participating {
		summary := fmt.tprintf("Your honour: %s   ·   Your dishonour: %s", gather_pick_name(state, state.honour_pick), gather_pick_name(state, state.dishonour_pick))
		ui.write(u, ui.BODY, gather_fit(u, ui.BODY, summary, view_w - 2 * m - 120), {m, 440}, ui.MUTED)
	} else {
		ui.write(u, ui.BODY, "Waiting for the players to finish...", {m, 440}, ui.MUTED)
	}
	total := max(int(state.roster_count), 1)
	ready_count := min(int(state.honour_ready_count), total)
	gather_text_right(u, ui.BOLD, fmt.tprintf("%d/%d READY", ready_count, total), view_w - m, 438, ui.ACCENT if state.honour_ready else ui.MUTED)
	gather_draw_pointer(match, u)
	rlgl.EnableBackfaceCulling()
}

// ---------------------------------------------------------------------------------
// Stats: the series, the two teams' totals and players, and the queue's return.

@(private = "file")
Gather_Stats :: struct {
	kills, deaths, assists, dealt, taken, cap, grab, ret, hs, hit, fired, hon, dis: u32,
}

@(private = "file")
gather_stats_of :: proc(e: ^net.Gather_Summary_Entry) -> Gather_Stats {
	return {
		kills   = e.kills,
		deaths  = e.deaths,
		assists = e.assists,
		dealt   = e.damage_dealt,
		taken   = e.damage_taken,
		cap     = e.captures,
		grab    = e.flag_grabs,
		ret     = e.flag_returns,
		hs      = e.headshots,
		hit     = e.shots_hit,
		fired   = e.shots_fired,
		hon     = u32(e.honour),
		dis     = u32(e.dishonour),
	}
}

@(private = "file")
gather_stats_add :: proc(total: ^Gather_Stats, s: Gather_Stats) {
	total.kills += s.kills
	total.deaths += s.deaths
	total.assists += s.assists
	total.dealt += s.dealt
	total.taken += s.taken
	total.cap += s.cap
	total.grab += s.grab
	total.ret += s.ret
	total.hs += s.hs
	total.hit += s.hit
	total.fired += s.fired
	total.hon += s.hon
	total.dis += s.dis
}

@(private = "file")
gather_kd_text :: proc(kills, deaths: u32) -> string {
	if deaths > 0 do return fmt.tprintf("%.2f", f32(kills) / f32(deaths))
	return "INF" if kills > 0 else "0.00"
}

@(private = "file")
gather_acc_text :: proc(hits, fired: u32) -> string {
	if fired == 0 do return "—"
	pct := min(int(f32(hits) * 100 / f32(fired) + 0.5), 100)
	return fmt.tprintf("%d%%", pct)
}

// The stats table's columns, anchored from the panel's right edge so a narrow view keeps
// every number and a wide one gives the names room.
@(private = "file")
Stats_Cols :: struct {
	name_x, name_w: f32,
	k, d, a, kd:    f32,
	dealt, taken:   f32,
	cap, grab:      f32,
	hs, acc, hon:   f32,
}

@(private = "file")
gather_stats_cols :: proc(x, w: f32) -> (c: Stats_Cols) {
	right := x + w - 12
	c.hon = right
	right -= 48
	c.acc = right
	right -= 38
	c.hs = right
	right -= 26
	c.grab = right
	right -= 54
	c.cap = right
	right -= 30
	c.taken = right
	right -= 46
	c.dealt = right
	right -= 46
	c.kd = right
	right -= 36
	c.a = right
	right -= 24
	c.d = right
	right -= 26
	c.k = right
	right -= 24
	c.name_x = x + 12
	c.name_w = max(right - c.name_x, 40)
	return
}

@(private = "file")
gather_draw_stats_values :: proc(u: ^ui.Ui, cols: Stats_Cols, y: f32, style: ui.Style, color: rl.Color, s: Gather_Stats) {
	gather_text_right(u, style, fmt.tprintf("%d", s.kills), cols.k, y, color)
	gather_text_right(u, style, fmt.tprintf("%d", s.deaths), cols.d, y, color)
	gather_text_right(u, style, fmt.tprintf("%d", s.assists), cols.a, y, color)
	gather_text_right(u, style, gather_kd_text(s.kills, s.deaths), cols.kd, y, color)
	gather_text_right(u, style, fmt.tprintf("%d", s.dealt), cols.dealt, y, color)
	gather_text_right(u, style, fmt.tprintf("%d", s.taken), cols.taken, y, color)
	gather_text_right(u, style, fmt.tprintf("%d", s.cap), cols.cap, y, color)
	gather_text_right(u, style, fmt.tprintf("%d/%d", s.grab, s.ret), cols.grab, y, color)
	gather_text_right(u, style, fmt.tprintf("%d", s.hs), cols.hs, y, color)
	gather_text_right(u, style, gather_acc_text(s.hit, s.fired), cols.acc, y, color)
	gather_text_right(u, style, fmt.tprintf("%d/%d", s.hon, s.dis), cols.hon, y, color)
}

@(private = "file")
gather_draw_stats_row :: proc(u: ^ui.Ui, cols: Stats_Cols, y: f32, entry: ^net.Gather_Summary_Entry, my_slot: u8, mvp: bool) {
	if mvp {
		// the MVP's row stands out: an accent wash, a bar at its left, the name in the accent
		ui.rrect(u, cols.name_x - 6, y - 2, cols.hon - cols.name_x + 12, 20, 3, {232, 80, 30, 34})
		ui.rrect(u, cols.name_x - 6, y - 1, 2, 18, 1, ui.ACCENT)
	}
	name := utils.short_string_text(&entry.name)
	color := ui.ACCENT if entry.slot == my_slot else ui.TEXT
	if mvp do color = ui.ACCENT
	ui.write(u, ui.BODY, gather_fit(u, ui.BODY, name, cols.name_w), {cols.name_x, y}, color)
	gather_draw_stats_values(u, cols, y, ui.BODY, ui.TEXT, gather_stats_of(entry))
}

@(private = "file")
gather_draw_stats_panel :: proc(
	u: ^ui.Ui,
	state: ^net.Msg_Gather_State,
	summary: ^net.Msg_Gather_Summary,
	team: net.Gather_Side,
	x, y, w, h: f32,
	my_slot: u8,
) {
	ui.box(u, x, y, w, h, {12, 15, 24, 255}, ui.BORDER_HOT)
	wins := state.alpha_wins if team == .Alpha else state.bravo_wins
	ui.write(u, ui.BOLD, fmt.tprintf("%s  ·  %d", gather_team_name(team), wins), {x + 12, y + 8}, gather_side_color(team))

	cols := gather_stats_cols(x, w)
	hy := y + 29
	ui.write(u, ui.TINY, "PLAYER", {cols.name_x, hy}, ui.FAINT)
	gather_text_right(u, ui.TINY, "K", cols.k, hy, ui.FAINT)
	gather_text_right(u, ui.TINY, "D", cols.d, hy, ui.FAINT)
	gather_text_right(u, ui.TINY, "A", cols.a, hy, ui.FAINT)
	gather_text_right(u, ui.TINY, "K/D", cols.kd, hy, ui.FAINT)
	gather_text_right(u, ui.TINY, "DEALT", cols.dealt, hy, ui.FAINT)
	gather_text_right(u, ui.TINY, "TAKEN", cols.taken, hy, ui.FAINT)
	gather_text_right(u, ui.TINY, "CAP", cols.cap, hy, ui.FAINT)
	gather_text_right(u, ui.TINY, "GRAB/RET", cols.grab, hy, ui.FAINT)
	gather_text_right(u, ui.TINY, "HS", cols.hs, hy, ui.FAINT)
	gather_text_right(u, ui.TINY, "ACC", cols.acc, hy, ui.FAINT)
	gather_text_right(u, ui.TINY, "HON/DIS", cols.hon, hy, ui.FAINT)
	ui.rule(u, x + 10, x + w - 10, y + 42, ui.LINE)

	row_y := y + 48
	shown := 0
	total: Gather_Stats
	for i in 0 ..< int(summary.count) {
		entry := &summary.players[i]
		if entry.team != team do continue
		mvp := summary.mvp_slot != net.GATHER_MVP_NONE && entry.slot == summary.mvp_slot
		gather_draw_stats_row(u, cols, row_y, entry, my_slot, mvp)
		gather_stats_add(&total, gather_stats_of(entry))
		row_y += 23
		shown += 1
	}
	if shown == 0 do ui.write(u, ui.BODY, "No players", {cols.name_x, row_y}, ui.FAINT)
	ui.rule(u, x + 10, x + w - 10, y + h - 35, ui.LINE)
	ty := y + h - 29
	ui.write(u, ui.BOLD, "TEAM TOTAL", {cols.name_x, ty}, ui.MUTED)
	gather_draw_stats_values(u, cols, ty, ui.BOLD, ui.TEXT, total)
}

@(private = "file")
gather_draw_stats_maps :: proc(u: ^ui.Ui, state: ^net.Msg_Gather_State, x, y, width: f32) {
	px := x
	ui.write(u, ui.BODY, "MAPS", {px, y}, ui.FAINT)
	px += ui.width_of(u, ui.BODY, "MAPS") + 12
	shown := 0
	for i in 0 ..< 3 {
		if state.map_names[i].length == 0 && state.map_results[i] == .None do continue
		if shown > 0 {
			ui.write(u, ui.BODY, "  ·  ", {px, y}, ui.FAINT)
			px += ui.width_of(u, ui.BODY, "  ·  ")
		}
		name := gather_map_title(utils.short_string_text(&state.map_names[i]))
		ui.write(u, ui.BODY, name, {px, y}, ui.MUTED)
		px += ui.width_of(u, ui.BODY, name)
		if result := state.map_results[i]; result != .None {
			label := fmt.tprintf(" — %s", gather_team_name(result))
			ui.write(u, ui.BODY, label, {px, y}, gather_side_color(result))
			px += ui.width_of(u, ui.BODY, label)
		}
		shown += 1
		if px > x + width do break
	}
}

@(private = "file")
gather_draw_stats :: proc(match: ^Match, u: ^ui.Ui, state: ^net.Msg_Gather_State) {
	view_w := u.width
	m := gather_margin(view_w)
	rlgl.DisableBackfaceCulling() // the overlay's shapes are wound either way, as the menu's
	ui.rect(u, 0, 0, view_w, ui.VIEW_HEIGHT, {8, 10, 17, 255}) // the full screen, over the HUD
	ui.write(u, ui.SECTION, fmt.tprintf("GATHER #%d  ·  STATS", state.match_id), {m, 12}, ui.ACCENT)
	timer := fmt.tprintf("QUEUE REOPENS IN  %d:%02d", state.vote_seconds / 60, state.vote_seconds % 60)
	gather_text_right(u, ui.BOLD, timer, view_w - m, 12, ui.WARN if state.vote_seconds <= 10 else ui.TEXT)

	alpha, bravo := state.alpha_wins, state.bravo_wins
	winner: string
	winner_color := ui.TEXT
	switch {
	case alpha > bravo: winner, winner_color = "ALPHA WINS", gather_side_color(.Alpha)
	case bravo > alpha: winner, winner_color = "BRAVO WINS", gather_side_color(.Bravo)
	case:               winner = "DRAW"
	}
	ui.write(u, ui.BOLD, winner, {m, 32}, winner_color)
	ui.write(u, ui.BOLD, fmt.tprintf("%d - %d", alpha, bravo), {m + ui.width_of(u, ui.BOLD, winner) + 12, 32}, ui.TEXT)
	gather_draw_stats_maps(u, state, m, 52, view_w - 2 * m)

	summary := &match.line.gather_summary
	summary_shown := match.line.gather_summary_known && summary.count > 0
	mvp_name := ""
	if summary_shown && summary.mvp_slot != net.GATHER_MVP_NONE {
		for i in 0 ..< int(summary.count) {
			if summary.players[i].slot == summary.mvp_slot {
				mvp_name = utils.short_string_text(&summary.players[i].name)
				break
			}
		}
	}
	if mvp_name != "" {
		// the series' MVP, over the header between the title and the clock
		label := fmt.tprintf("MVP: %s", mvp_name)
		pw := ui.width_of(u, ui.BOLD, label) + 24
		px := (view_w - pw) / 2
		ui.box(u, px, 7, pw, 22, {36, 24, 20, 255}, ui.ACCENT)
		gather_text_mid(u, ui.BOLD, label, view_w / 2, 7 + (22 - ui.height_of(u, ui.BOLD)) / 2, ui.ACCENT)
	}
	if !summary_shown {
		msg := "Loading stats..." if !match.line.gather_summary_known else "No stats were recorded."
		gather_text_mid(u, ui.BOLD, msg, view_w / 2, 210, ui.MUTED)
		if !match.line.gather_summary_known do gather_text_mid(u, ui.TINY, "The gather's summary is on its way.", view_w / 2, 234, ui.FAINT)
	} else {
		panel_h := f32(150)
		gather_draw_stats_panel(u, state, summary, .Alpha, m, 70, view_w - 2 * m, panel_h, u8(match.me))
		gather_draw_stats_panel(u, state, summary, .Bravo, m, 226, view_w - 2 * m, panel_h, u8(match.me))
	}
	gather_text_mid(u, ui.BODY, fmt.tprintf("Queue reopens in %d seconds.", state.vote_seconds), view_w / 2, 400, ui.MUTED)
	legend := "A assists  ·  DEALT/TAKEN damage  ·  GRAB/RET flag grabs/returns  ·  ACC shots hit/fired  ·  HON/DIS honour/dishonour"
	gather_text_mid_fit(u, ui.TINY, legend, view_w / 2, 428, view_w - 2 * m, ui.FAINT)
	rlgl.EnableBackfaceCulling()
}
