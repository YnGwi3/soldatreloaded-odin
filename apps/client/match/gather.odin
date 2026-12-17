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

SSF3_QUEUE_BTN_W :: f32(150)
SSF3_QUEUE_CHIP_H :: f32(28)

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
	if match.mode != .Online || match.line == nil do return false
	if ssf3_overlay_active(match) do return true // the fighting screen owns the waiting room
	if !match.line.gather_known do return false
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
// Geometry, shared by drawing and clicks (all in HUD units). The queue panel changes
// height with what it has to show (party members, candidates, an invitation), so its
// layout is built once from the same state, party and party view the drawing uses; the
// clicks only read the boxes from it.

Gather_Queue_Box :: struct {
	x, y, w, h: f32,
}

GATHER_QUEUE_Y :: f32(56)
GATHER_QUEUE_LINE_H :: f32(16)
GATHER_QUEUE_NOTE_H :: f32(15)
GATHER_QUEUE_ROW_H :: f32(18)
GATHER_QUEUE_CAND_H :: f32(24)
GATHER_QUEUE_BTN_H :: f32(26)
GATHER_QUEUE_BTN_GAP :: f32(6)
GATHER_QUEUE_BTN_W :: [3]f32{146, 142, 108}
GATHER_QUEUE_INVITE_W :: f32(66)
GATHER_QUEUE_LEAVE_W :: f32(120)

Gather_Queue_Layout :: struct {
	x, y, w, h:       f32,
	inner_x, inner_w: f32,
	title_y:          f32,
	status_texts:     [4]string,
	status_colors:    [4]rl.Color,
	status_count:     int,
	status_y:         f32,
	button_y:         f32,
	button_rect:      [3]Gather_Queue_Box,
	button_caption:   [3]string,
	button_action:    [3]net.Gather_Action,
	button_enabled:   [3]bool,
	note_texts:       [3]string,
	note_count:       int,
	note_y:           f32,
	has_invite:       bool,
	invite_title:     string,
	invite_note:      string,
	invite_y:         f32,
	invite_note_y:    f32,
	accept_rect:      Gather_Queue_Box,
	decline_rect:     Gather_Queue_Box,
	accept_enabled:   bool,
	has_party:        bool,
	party_title:      string,
	party_title_y:    f32,
	members_y:        f32,
	member_count:     int,
	queued_note:      string,
	queued_note_y:    f32,
	candidates_title: string,
	candidates_title_y: f32,
	candidate_count:  int,
	candidate_name_x: [net.GATHER_PARTY_CANDIDATES_MAX]f32,
	candidate_name_y: [net.GATHER_PARTY_CANDIDATES_MAX]f32,
	candidate_button: [net.GATHER_PARTY_CANDIDATES_MAX]Gather_Queue_Box,
	candidate_note:   string,
	candidate_note_y: f32,
	leave_party_enabled: bool,
	leave_party_note:    string,
	leave_party_y:       f32,
	leave_party_rect:    Gather_Queue_Box,
	hint:             string,
	hint_y:           f32,
	// SSF3, above the deathmatch: the four-fighter picker and JOIN SSF3.
	ssf3_rule_y:      f32,
	ssf3_title_y:     f32,
	ssf3_status:      string,
	ssf3_status_color: rl.Color,
	ssf3_chips:       [net.SSF3_FIGHTER_COUNT]Gather_Queue_Box,
	ssf3_row_y:       f32,
	ssf3_hint:        string,
	ssf3_button:      Gather_Queue_Box,
	ssf3_button_caption: string,
	ssf3_button_enabled: bool,
	ssf3_picker_enabled: bool,
	ssf3_selected:    net.SSF3_Fighter,
	ssf3_note:        string,
	ssf3_note_y:      f32,
	rule_y:           f32,
	dm_y:             f32,
	dm_text:          string,
	dm_button:        Gather_Queue_Box,
}

gather_queue_layout :: proc(
	state: ^net.Msg_Gather_State,
	party: ^net.Msg_Gather_Party,
	party_known: bool,
	pui: online.Gather_Party_UI,
	view_w: f32,
	ssf3: ^net.Msg_SSF3_State,
	ssf3_known: bool,
	my_slot: u8,
	signed_in: bool,
) -> (l: Gather_Queue_Layout) {
	l.w = clamp(view_w - 140, 440, 500)
	l.x = (view_w - l.w) / 2
	l.y = GATHER_QUEUE_Y
	l.inner_x, l.inner_w = l.x + 14, l.w - 28
	cur := l.y + 10
	l.title_y = cur
	cur += 20

	// What the queue and the waiting clan are doing.
	l.status_y = cur
	if pui.public_status != "" {
		l.status_texts[l.status_count] = pui.public_status
		l.status_colors[l.status_count] = ui.ACCENT if pui.public_queued || pui.clan_queued else ui.TEXT
		l.status_count += 1
	}
	if pui.clan_note != "" {
		l.status_texts[l.status_count] = pui.clan_note
		l.status_colors[l.status_count] = ui.ACCENT if pui.clan_queued else ui.WARN
		l.status_count += 1
	}
	if pui.actions_note != "" {
		l.status_texts[l.status_count] = pui.actions_note
		l.status_colors[l.status_count] = ui.WARN
		l.status_count += 1
	}
	cur += f32(l.status_count) * GATHER_QUEUE_LINE_H + 6

	// The three buttons.
	l.button_y = cur
	btn_w := GATHER_QUEUE_BTN_W
	bx := l.inner_x + (l.inner_w - (btn_w[0] + btn_w[1] + btn_w[2] + GATHER_QUEUE_BTN_GAP * 2)) / 2
	if bx < l.inner_x do bx = l.inner_x
	for i in 0 ..< 3 {
		l.button_rect[i] = {bx, cur, btn_w[i], GATHER_QUEUE_BTN_H}
		bx += btn_w[i] + GATHER_QUEUE_BTN_GAP
	}
	l.button_caption[0] = "LEAVE QUEUE" if pui.queue_leave else "FIND PUBLIC GATHER"
	l.button_caption[1] = "PLAY WITH FRIENDS"
	l.button_caption[2] = "CLAN GATHER"
	l.button_enabled = {pui.queue_enabled, pui.friends_enabled, pui.clan_enabled}
	l.button_action = {.Leave_Queue if pui.queue_leave else .Join_Queue, .Start_Friend_Party, .Join_Clan_Queue}
	cur += GATHER_QUEUE_BTN_H

	// Why a button can't be pressed, when the waiting room is open.
	if pui.actions_open {
		l.note_y = cur + 5
		if pui.queue_note != "" {
			l.note_texts[l.note_count] = pui.queue_note
			l.note_count += 1
		}
		if pui.friends_note != "" {
			l.note_texts[l.note_count] = pui.friends_note
			l.note_count += 1
		}
		if pui.clan_action_note != "" {
			l.note_texts[l.note_count] = pui.clan_action_note
			l.note_count += 1
		}
		cur = l.note_y + f32(l.note_count) * GATHER_QUEUE_NOTE_H
	}

	// An invitation to this player.
	if pui.has_invite {
		cur += 8
		l.has_invite = true
		l.invite_y = cur
		l.invite_title = pui.invite_title
		cur += GATHER_QUEUE_LINE_H
		if pui.accept_note != "" {
			l.invite_note = pui.accept_note
			l.invite_note_y = cur
			cur += 14
		}
		l.accept_enabled = pui.accept_enabled
		l.accept_rect = {l.inner_x, cur + 2, 104, 24}
		l.decline_rect = {l.inner_x + 112, cur + 2, 108, 24}
		cur += 26
	}

	// This player's party: kind, leader, members, queue state, candidates and the way
	// out. Candidates sit in two columns so even eight fit in the panel.
	if pui.in_party {
		cur += 8
		l.has_party = true
		l.party_title = fmt.tprintf("%s PARTY · %d/%d", "FRIENDS" if pui.kind == .Friends else "CLAN", pui.member_count, net.GATHER_PARTY_MAX)
		l.party_title_y = cur
		cur += 16
		l.members_y = cur
		l.member_count = pui.member_count
		cur += f32(l.member_count) * GATHER_QUEUE_ROW_H
		l.queued_note = pui.queued_note
		l.queued_note_y = cur
		if pui.queued_note != "" do cur += GATHER_QUEUE_LINE_H
		if pui.show_candidates && party_known {
			cur += 4
			l.candidates_title = pui.candidates_title
			l.candidates_title_y = cur
			cur += 14
			count := int(party.candidate_count)
			if count > net.GATHER_PARTY_CANDIDATES_MAX do count = net.GATHER_PARTY_CANDIDATES_MAX
			l.candidate_count = count
			col_gap := f32(8)
			col_w := (l.inner_w - col_gap) / 2
			for i in 0 ..< count {
				col := i %% 2
				row := i / 2
				cx := l.inner_x + f32(col) * (col_w + col_gap)
				cy := cur + f32(row) * GATHER_QUEUE_CAND_H
				l.candidate_name_x[i] = cx
				l.candidate_name_y[i] = cy
				l.candidate_button[i] = {cx + col_w - GATHER_QUEUE_INVITE_W, cy + 1, GATHER_QUEUE_INVITE_W, 22}
			}
			cur += f32((count + 1) / 2) * GATHER_QUEUE_CAND_H
		} else if pui.candidate_note != "" {
			cur += 4
			l.candidate_note = pui.candidate_note
			l.candidate_note_y = cur
			cur += 14
		}
		cur += 4
		l.leave_party_enabled = pui.leave_party_enabled
		l.leave_party_note = pui.leave_party_note
		l.leave_party_y = cur
		l.leave_party_rect = {l.inner_x, cur + 1, GATHER_QUEUE_LEAVE_W, 22}
		cur += 28
	}

	// A first-timer's word on what the two party buttons are, while there is no party
	// panel to say it.
	if !pui.in_party {
		cur += 6
		l.hint = "Friends parties stay on one team (max 3) · CLAN GATHER is clan-vs-clan 3v3."
		l.hint_y = cur
		cur += 14
	}

	// SSF3, above the waiting-room deathmatch: the 1v1 fighting minigame, its four
	// fighters and JOIN SSF3. While SSF3 runs the full overlay replaces this panel; here
	// it is the way in, above JOIN DEATHMATCH as on the Gather page.
	cur += 5
	l.ssf3_rule_y = cur
	cur += 7
	l.ssf3_title_y = cur
	if ssf3_known {
		l.ssf3_status = online.ssf3_status(ssf3, false, nil)
		l.ssf3_status_color = ui.ACCENT if ssf3.active else ui.MUTED
	} else {
		l.ssf3_status = "Waiting for the SSF3 state..."
		l.ssf3_status_color = ui.MUTED
	}
	cur += 15
	chip_gap := f32(6)
	chip_w := (l.inner_w - chip_gap * 3) / 4
	for i in 0 ..< net.SSF3_FIGHTER_COUNT {
		l.ssf3_chips[i] = {l.inner_x + f32(i) * (chip_w + chip_gap), cur + 1, chip_w, SSF3_QUEUE_CHIP_H}
	}
	cur += SSF3_QUEUE_CHIP_H + 4
	l.ssf3_row_y = cur
	l.ssf3_selected = online.ssf3_selected_fighter(ssf3, ssf3_known, my_slot)
	sel_info := online.ssf3_fighter_info(l.ssf3_selected)
	l.ssf3_hint = fmt.tprintf("%s: %s — %s", sel_info.name, sel_info.special, sel_info.hint)
	can_join, join_note := online.ssf3_can_join(ssf3, ssf3_known, my_slot, signed_in)
	l.ssf3_button_enabled = can_join
	l.ssf3_picker_enabled = online.ssf3_can_select(ssf3, ssf3_known, my_slot)
	l.ssf3_button_caption = "JOIN SSF3"
	l.ssf3_button = {l.x + l.w - 14 - SSF3_QUEUE_BTN_W, cur, SSF3_QUEUE_BTN_W, 24}
	cur += 24
	if !l.ssf3_button_enabled && join_note != "" {
		l.ssf3_note = join_note
		l.ssf3_note_y = cur + 2
		cur += 13
	}

	// The waiting-room deathmatch, below SSF3.
	cur += 4
	l.rule_y = cur
	l.dm_y = cur + 8
	l.dm_text = gather_dm_status(state)
	l.dm_button = {l.x + l.w - 14 - GATHER_DM_BUTTON_W, l.dm_y, GATHER_DM_BUTTON_W, 24}
	l.h = l.dm_y + 24 + 12 - l.y
	return
}

// While a deathmatch round is under way the queue panel is put away, but a party
// invitation can still come (the waiting room stays idle): show it in a compact bar
// under the deathmatch hint so it can be accepted or declined without leaving the game.
Gather_DM_Invite_Layout :: struct {
	x, y, w, h:  f32,
	title:       string,
	note:        string,
	title_y:     f32,
	note_y:      f32,
	accept_rect: Gather_Queue_Box,
	decline_rect: Gather_Queue_Box,
	accept_enabled: bool,
}

gather_dm_invite_layout :: proc(view_w: f32, pui: online.Gather_Party_UI) -> (l: Gather_DM_Invite_Layout) {
	if !pui.has_invite do return
	l.w = clamp(view_w - 80, 440, 560)
	l.x = (view_w - l.w) / 2
	l.y = 38
	l.title = pui.invite_title
	l.note = pui.accept_note
	l.accept_enabled = pui.accept_enabled
	l.h = 40 if l.note != "" else 32
	l.title_y = l.y + 6 if l.note != "" else l.y + 9
	l.note_y = l.y + 22
	aw, dw := f32(82), f32(88)
	dx := l.x + l.w - 14 - dw
	l.decline_rect = {dx, l.y + 5, dw, 22}
	l.accept_rect = {dx - 8 - aw, l.y + 5, aw, 22}
	return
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
	if match.mode != .Online || match.line == nil do return
	// While SSF3 runs, the fighting overlay has the whole screen and its own buttons.
	if ssf3_overlay_active(match) {
		match.hud.scoreboard = false
		match.hud.stats = false
		if match.settings || hud.menus_any_open(&match.hud.menus) do return
		ssf3_panel_input(match)
		return
	}
	if !match.line.gather_known do return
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
		if gather_dm_active(match) {
			// The big queue panel is put away during the round, but an invitation can
			// still be accepted from its small bar under the deathmatch hint.
			if match.line.gather_party_known && match.line.gather_party.invite_count > 0 {
				pui := online.gather_party_ui(&state, &match.line.gather_party, true, u8(match.me), match.line.hello.token.length > 0)
				il := gather_dm_invite_layout(view_w, pui)
				if il.accept_enabled && gather_inside(point, il.accept_rect.x, il.accept_rect.y, il.accept_rect.w, il.accept_rect.h) {
					online.line_gather_action(match.line, .Party_Accept, target = pui.invite.leader_slot)
					return
				}
				if gather_inside(point, il.decline_rect.x, il.decline_rect.y, il.decline_rect.w, il.decline_rect.h) {
					online.line_gather_action(match.line, .Party_Decline)
					return
				}
			}
			return
		}
		party := &match.line.gather_party
		pui := online.gather_party_ui(&state, party, match.line.gather_party_known, u8(match.me), match.line.hello.token.length > 0)
		ssf3 := &match.line.ssf3
		ssf3_known := match.line.ssf3_known
		my_slot := u8(match.me)
		signed_in := match.line.hello.token.length > 0
		l := gather_queue_layout(&state, party, match.line.gather_party_known, pui, view_w, ssf3, ssf3_known, my_slot, signed_in)
		for i in 0 ..< 3 {
			b := l.button_rect[i]
			if l.button_enabled[i] && gather_inside(point, b.x, b.y, b.w, b.h) {
				online.line_gather_action(match.line, l.button_action[i])
				return
			}
		}
		if l.has_invite {
			a := l.accept_rect
			if l.accept_enabled && gather_inside(point, a.x, a.y, a.w, a.h) {
				online.line_gather_action(match.line, .Party_Accept, target = pui.invite.leader_slot)
				return
			}
			d := l.decline_rect
			if gather_inside(point, d.x, d.y, d.w, d.h) {
				online.line_gather_action(match.line, .Party_Decline)
				return
			}
		}
		if l.has_party {
			for i in 0 ..< l.candidate_count {
				b := l.candidate_button[i]
				if gather_inside(point, b.x, b.y, b.w, b.h) {
					online.line_gather_action(match.line, .Party_Invite, target = party.candidates[i].slot)
					return
				}
			}
			b := l.leave_party_rect
			if l.leave_party_enabled && gather_inside(point, b.x, b.y, b.w, b.h) {
				online.line_gather_action(match.line, .Party_Leave)
				return
			}
		}
		// SSF3, above the deathmatch: the fighter picker and JOIN SSF3.
		for fighter in net.SSF3_Fighter {
			b := l.ssf3_chips[int(fighter)]
			if l.ssf3_picker_enabled && gather_inside(point, b.x, b.y, b.w, b.h) {
				match.input.clicked = true
				ssf3_pick_fighter(match, fighter)
				return
			}
		}
		if l.ssf3_button_enabled && gather_inside(point, l.ssf3_button.x, l.ssf3_button.y, l.ssf3_button.w, l.ssf3_button.h) {
			match.input.clicked = true
			ssf3_join(match, l.ssf3_selected)
			return
		}
		d := l.dm_button
		if gather_inside(point, d.x, d.y, d.w, d.h) {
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
	if match.mode != .Online || match.line == nil do return
	if ssf3_overlay_active(match) do return // the SSF3 overlay is drawn in match_draw in its place
	if !match.line.gather_known do return
	if .Escape in match.hud.menus.open do return
	state := match.line.gather
	view_w := u.width
	switch state.phase {
	case .Idle:
		if gather_dm_active(match) {
			gather_draw_dm_hint(match, u, view_w, &state)
			gather_draw_dm_invite(match, u, view_w, &state)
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
	party := &match.line.gather_party
	party_known := match.line.gather_party_known
	my_slot := u8(match.me)
	pui := online.gather_party_ui(&state, party, party_known, my_slot, match.line.hello.token.length > 0)
	ssf3 := &match.line.ssf3
	ssf3_known := match.line.ssf3_known
	signed_in := match.line.hello.token.length > 0
	l := gather_queue_layout(&state, party, party_known, pui, view_w, ssf3, ssf3_known, my_slot, signed_in)
	x, y, w, h := l.x, l.y, l.w, l.h
	gather_panel_box(u, x, y, w, h)
	ui.write(u, ui.SECTION, "GATHER QUEUE", {x + 14, l.title_y}, ui.ACCENT)

	// The queue, the waiting clan and why the buttons are all away, if they are.
	for i in 0 ..< l.status_count {
		text := gather_fit(u, ui.BODY, l.status_texts[i], l.inner_w)
		ui.write(u, ui.BODY, text, {x + 14, l.status_y + f32(i) * GATHER_QUEUE_LINE_H}, l.status_colors[i])
	}

	// FIND PUBLIC GATHER (or LEAVE QUEUE), PLAY WITH FRIENDS, CLAN GATHER.
	for i in 0 ..< 3 {
		b := l.button_rect[i]
		primary := l.button_enabled[i] && l.button_action[i] != .Leave_Queue
		gather_button_style(u, b.x, b.y, b.w, b.h, l.button_caption[i], primary, false, l.button_enabled[i])
	}
	for i in 0 ..< l.note_count {
		text := gather_fit(u, ui.TINY, l.note_texts[i], l.inner_w)
		ui.write(u, ui.TINY, text, {x + 14, l.note_y + f32(i) * GATHER_QUEUE_NOTE_H}, ui.WARN)
	}

	// An invitation to this player.
	if l.has_invite {
		ui.write(u, ui.BODY, gather_fit(u, ui.BODY, l.invite_title, l.inner_w), {x + 14, l.invite_y}, ui.ACCENT)
		if l.invite_note != "" {
			ui.write(u, ui.TINY, gather_fit(u, ui.TINY, l.invite_note, l.inner_w), {x + 14, l.invite_note_y}, ui.WARN)
		}
		a, d := l.accept_rect, l.decline_rect
		gather_button_style(u, a.x, a.y, a.w, a.h, "ACCEPT", l.accept_enabled, false, l.accept_enabled)
		gather_button_style(u, d.x, d.y, d.w, d.h, "DECLINE", false, false, true)
	}

	// This player's party.
	if l.has_party {
		ui.write(u, ui.SECTION, l.party_title, {x + 14, l.party_title_y}, ui.ACCENT)
		col_gap := f32(8)
		col_w := (l.inner_w - col_gap) / 2
		for i in 0 ..< l.member_count {
			member := &party.members[i]
			row_y := l.members_y + f32(i) * GATHER_QUEUE_ROW_H
			is_me := member.slot == my_slot
			name := utils.short_string_text(&member.name)
			label := fmt.tprintf("%s (you)", name) if is_me else name
			ui.write(u, ui.BODY, gather_fit(u, ui.BODY, label, l.inner_w - 84), {x + 14, row_y + (GATHER_QUEUE_ROW_H - ui.height_of(u, ui.BODY)) / 2}, ui.ACCENT if is_me else ui.TEXT)
			role := "LEADER" if member.slot == pui.leader_slot || member.leader else "MEMBER"
			gather_text_right(u, ui.TINY, role, x + w - 14, row_y + (GATHER_QUEUE_ROW_H - ui.height_of(u, ui.TINY)) / 2, ui.ACCENT if role == "LEADER" else ui.MUTED)
		}
		if l.queued_note != "" {
			ui.write(u, ui.BODY, gather_fit(u, ui.BODY, l.queued_note, l.inner_w), {x + 14, l.queued_note_y}, ui.ACCENT if pui.queued else ui.MUTED)
		}
		if l.candidate_count > 0 {
			ui.write(u, ui.TINY, gather_fit(u, ui.TINY, l.candidates_title, l.inner_w), {x + 14, l.candidates_title_y}, ui.MUTED)
			for i in 0 ..< l.candidate_count {
				candidate := &party.candidates[i]
				ui.write(u, ui.BODY, gather_fit(u, ui.BODY, utils.short_string_text(&candidate.name), col_w - GATHER_QUEUE_INVITE_W - 6), {l.candidate_name_x[i], l.candidate_name_y[i] + (GATHER_QUEUE_CAND_H - ui.height_of(u, ui.BODY)) / 2}, ui.TEXT)
				b := l.candidate_button[i]
				gather_button_style(u, b.x, b.y, b.w, b.h, "INVITE", false, false, true)
			}
		} else if l.candidate_note != "" {
			ui.write(u, ui.TINY, gather_fit(u, ui.TINY, l.candidate_note, l.inner_w), {x + 14, l.candidate_note_y}, ui.MUTED)
		}
		b := l.leave_party_rect
		gather_button_style(u, b.x, b.y, b.w, b.h, "LEAVE PARTY", false, false, l.leave_party_enabled)
		if l.leave_party_note != "" {
			note_x := b.x + b.w + 8
			ui.write(u, ui.TINY, gather_fit(u, ui.TINY, l.leave_party_note, l.inner_x + l.inner_w - note_x), {note_x, l.leave_party_y + (22 - ui.height_of(u, ui.TINY)) / 2}, ui.MUTED)
		}
	}
	if l.hint != "" {
		ui.write(u, ui.TINY, gather_fit(u, ui.TINY, l.hint, l.inner_w), {x + 14, l.hint_y}, ui.MUTED)
	}

	// SSF3, above the waiting-room deathmatch: the four-fighter picker and JOIN SSF3.
	ui.rule(u, x + 14, x + w - 14, l.ssf3_rule_y, ui.LINE)
	ui.write(u, ui.SECTION, "SSF3", {x + 14, l.ssf3_title_y}, ui.ACCENT)
	ssf3_w := ui.width_of(u, ui.SECTION, "SSF3")
	ui.write(u, ui.TINY, gather_fit(u, ui.TINY, l.ssf3_status, l.inner_w - ssf3_w - 12), {x + 14 + ssf3_w + 10, l.ssf3_title_y + 3}, l.ssf3_status_color)
	for fighter in net.SSF3_Fighter {
		b := l.ssf3_chips[int(fighter)]
		chosen := l.ssf3_selected == fighter
		enabled := l.ssf3_picker_enabled
		fill, border := ui.CONTROL, ui.BORDER_HOT
		if chosen {
			fill, border = ui.ACCENT_SOFT, ui.ACCENT
		}
		if !enabled do fill, border = ui.DISABLED, ui.DISABLED_EDGE
		ui.box(u, b.x, b.y, b.w, b.h, fill, border)
		info := online.ssf3_fighter_info(fighter)
		col := rl.Color(info.color)
		if !enabled && !chosen do col = {col.r, col.g, col.b, 120}
		gather_text_mid_fit(u, ui.BOLD, info.name, b.x + b.w / 2, b.y + 3, b.w - 8, ui.TEXT if enabled || chosen else ui.FAINT)
		gather_text_mid_fit(u, ui.TINY, info.special, b.x + b.w / 2, b.y + 16, b.w - 8, col)
	}
	ui.write(u, ui.TINY, gather_fit(u, ui.TINY, l.ssf3_hint, l.ssf3_button.x - 10 - (x + 14)), {x + 14, l.ssf3_row_y + 8}, ui.MUTED)
	gather_button_style(u, l.ssf3_button.x, l.ssf3_button.y, l.ssf3_button.w, l.ssf3_button.h, l.ssf3_button_caption, l.ssf3_button_enabled, false, l.ssf3_button_enabled)
	if l.ssf3_note != "" {
		ui.write(u, ui.TINY, gather_fit(u, ui.TINY, l.ssf3_note, l.inner_w), {x + 14, l.ssf3_note_y}, ui.WARN)
	}

	// The waiting-room deathmatch, below the queue: the count and map, and its toggle.
	ui.rule(u, x + 14, x + w - 14, l.rule_y, ui.LINE)
	d := l.dm_button
	ui.write(u, ui.BODY, gather_fit(u, ui.BODY, l.dm_text, d.x - 10 - (x + 14)), {x + 14, d.y + (d.h - ui.height_of(u, ui.BODY)) / 2}, ui.ACCENT if state.dm_joined else ui.TEXT)
	gather_button_style(u, d.x, d.y, d.w, d.h, "LEAVE DEATHMATCH" if state.dm_joined else "JOIN DEATHMATCH", !state.dm_joined, state.dm_joined, true)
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

// An invitation while a deathmatch round runs: one bar under the deathmatch hint, with
// ACCEPT and DECLINE. Only the invitee sees it; the rest of the HUD stays the game's.
@(private = "file")
gather_draw_dm_invite :: proc(match: ^Match, u: ^ui.Ui, view_w: f32, state: ^net.Msg_Gather_State) {
	pui := online.gather_party_ui(state, &match.line.gather_party, match.line.gather_party_known, u8(match.me), match.line.hello.token.length > 0)
	if !pui.has_invite do return
	il := gather_dm_invite_layout(view_w, pui)
	gather_panel_box(u, il.x, il.y, il.w, il.h)
	title_w := il.accept_rect.x - 10 - (il.x + 12)
	ui.write(u, ui.BODY, gather_fit(u, ui.BODY, il.title, title_w), {il.x + 12, il.title_y}, ui.ACCENT)
	if il.note != "" {
		ui.write(u, ui.TINY, gather_fit(u, ui.TINY, il.note, title_w), {il.x + 12, il.note_y}, ui.WARN)
	}
	a, d := il.accept_rect, il.decline_rect
	gather_button_style(u, a.x, a.y, a.w, a.h, "ACCEPT", il.accept_enabled, false, il.accept_enabled)
	gather_button_style(u, d.x, d.y, d.w, d.h, "DECLINE", false, false, true)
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
