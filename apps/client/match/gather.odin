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
import "../input"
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
GATHER_BUTTON_FILL :: rl.Color{44, 62, 96, 255}
GATHER_BUTTON_EDGE :: rl.Color{108, 143, 204, 255}

// The compact mini-game bar over an active deathmatch: its full width, its four buttons'
// widths and the panel's header button that hides the queue panel again.
GATHER_DM_BAR_Y :: f32(8)
GATHER_DM_BAR_H :: f32(82)
GATHER_DM_BAR_W_MAX :: f32(660)
GATHER_OVERLAY_FADE_TICKS :: u32(45) // 0.75 s fade-in for full-screen gather overlays
GATHER_OVERLAY_MAX_ALPHA :: u8(230) // never more than 90% opacity for a big screen
GATHER_DM_BAR_GAP :: f32(6)
GATHER_DM_BAR_BTN_W :: [4]f32{134, 150, 86, 102}
GATHER_DM_HIDE_W :: f32(96)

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
	if ssm_overlay_active(match) do return true // the fighting screen owns the waiting room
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
	ui.box(u, x, y, w, h, {10, 13, 21, GATHER_OVERLAY_MAX_ALPHA}, ui.BORDER_HOT)
}

// The map picker and the map-3 vote screen are full-screen modal moments: dim the map behind them
// and put a strong, dark settings-like panel on top so the map list stays readable
// whatever the map underneath looks like.
@(private = "file")
gather_modal_backdrop :: proc(u: ^ui.Ui) {
	ui.rect(u, 0, 0, u.width, ui.VIEW_HEIGHT, {0, 0, 0, 155})
}

@(private = "file")
gather_modal_box :: proc(u: ^ui.Ui, x, y, w, h: f32) {
	ui.box(u, x, y, w, h, {8, 10, 17, GATHER_OVERLAY_MAX_ALPHA}, ui.BORDER_HOT)
}

@(private = "file")
gather_overlay_fade :: proc(match: ^Match) -> f32 {
	elapsed := match.game.world.tick - match.overlay_tick
	if elapsed >= GATHER_OVERLAY_FADE_TICKS do return 1
	t := f32(elapsed) / f32(GATHER_OVERLAY_FADE_TICKS)
	return t * t * (3 - 2 * t)
}

@(private = "file")
gather_overlay_veil :: proc(u: ^ui.Ui, fade: f32) {
	if fade >= 1 do return
	alpha := u8(f32(GATHER_OVERLAY_MAX_ALPHA) * (1 - fade))
	ui.rect(u, 0, 0, u.width, ui.VIEW_HEIGHT, {8, 10, 17, alpha})
}

@(private = "file")
gather_button_style :: proc(u: ^ui.Ui, x, y, w, h: f32, label: string, primary, chosen, enabled: bool, hint := "") {
	fill, border, text := ui.CONTROL, ui.BORDER_HOT, ui.TEXT
	if chosen {
		fill, border, text = ui.ACCENT_SOFT, ui.ACCENT, ui.TEXT
	} else if !enabled {
		fill, border, text = {30, 34, 44, 255}, ui.DISABLED_EDGE, ui.FAINT
	} else if primary {
		fill, border = ui.ACCENT, ui.ACCENT_HOT
	} else {
		fill, border, text = GATHER_BUTTON_FILL, GATHER_BUTTON_EDGE, ui.TEXT
	}
	ui.box(u, x, y, w, h, fill, border)
	if hint != "" {
		label_h := ui.height_of(u, ui.BOLD)
		hint_h := ui.height_of(u, ui.TINY)
		cy := y + (h - label_h - hint_h - 1) / 2
		gather_text_mid(u, ui.BOLD, label, x + w / 2, cy, ui.TEXT if (primary || chosen) && enabled else text)
		gather_text_mid(u, ui.TINY, hint, x + w / 2, cy + label_h + 1, ui.with_alpha(ui.TEXT, 190))
	} else {
		cy := y + (h - ui.height_of(u, ui.BOLD)) / 2
		gather_text_mid(u, ui.BOLD, label, x + w / 2, cy, ui.TEXT if (primary || chosen) && enabled else text)
	}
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
// Geometry, shared by drawing and clicks (all in HUD units): a box the mini-game bar
// and the invitation bar lay their buttons out in.

Gather_Queue_Box :: struct {
	x, y, w, h: f32,
}

// The mini-game bar's controls, by what they do.
Gather_Bar_Action :: enum {
	Join_Queue,
	Leave_Queue,
	Join_Deathmatch,
	Leave_Deathmatch,
	Join_SSM,
	Gather_Menu,
}

Gather_Bar_Kind :: enum {
	Waiting,    // the idle waiting room, neither mini-game on
	Deathmatch, // a deathmatch round under way
}

// The compact mini-game bar over the waiting room and the running deathmatch: the public
// gather queue's state, the mini-game's status, and direct controls. The SSM overlay
// draws its own strip and picker in its place.
Gather_Bar :: struct {
	kind:         Gather_Bar_Kind,
	x, y, w, h:   f32,
	title:        string,
	queue_text:   string,
	queue_color:  rl.Color,
	queue_names:  string,
	hide_hint:    string, // the key bound to toggle the lobby bar, e.g. "F6"
	button_count: int,
	button:       [4]Gather_Queue_Box,
	caption:      [4]string,
	hint:         [4]string,
	enabled:      [4]bool,
	primary:      [4]bool,
	action:       [4]Gather_Bar_Action,
}

gather_bar_layout :: proc(match: ^Match, state: ^net.Msg_Gather_State, pui_in: online.Gather_Party_UI, view_w: f32) -> (bar: Gather_Bar) {
	pui := pui_in
	bar.kind = .Deathmatch if gather_dm_active(match) else .Waiting
	bar.w = min(view_w - 24, GATHER_DM_BAR_W_MAX)
	bar.x = (view_w - bar.w) / 2
	bar.y = GATHER_DM_BAR_Y
	bar.h = GATHER_DM_BAR_H
	qtext, qkind := online.gather_public_queue_line(state, &pui)
	bar.queue_text = qtext
	bar.queue_color = ui.ACCENT if qkind == .In else ui.TEXT if qkind == .Waiting else ui.MUTED
	bar.queue_names = online.gather_queue_names_text(state)
	hide_keys := input.binds_of(match.config.binds, res.DEFAULT_BINDS[:], "toggle lobbybar")
	if hide_keys[0] != "" do bar.hide_hint = strings.to_upper(hide_keys[0], context.temp_allocator)

	signed_in := match.line.hello.token.length > 0
	can_ssm, _ := online.ssm_can_join(&match.line.ssm, match.line.ssm_known, u8(match.me), signed_in)
	if bar.kind == .Deathmatch {
		map_name := gather_map_title(utils.short_string_text(&state.dm_map))
		if map_name == "" do map_name = gather_map_title(utils.short_string_text(&match.line.map_name))
		title := "MINI-GAME  ·  DEATHMATCH"
		if map_name != "" do title = fmt.tprintf("%s  ·  %s", title, map_name)
		bar.title = fmt.tprintf("%s  ·  %d PLAYER%s", title, int(state.dm_count), "" if state.dm_count == 1 else "S")
		bar.button_count = 4
		bar.caption[0] = "LEAVE DEATHMATCH" if state.dm_joined else "JOIN DEATHMATCH"
		bar.enabled[0] = true
		bar.primary[0] = !state.dm_joined
		bar.action[0] = .Leave_Deathmatch if state.dm_joined else .Join_Deathmatch
		bar.caption[1] = "LEAVE QUEUE" if pui.queue_leave else "JOIN PUBLIC GATHER"
		bar.enabled[1] = pui.queue_enabled
		bar.primary[1] = pui.queue_enabled && !pui.queue_leave
		bar.action[1] = .Leave_Queue if pui.queue_leave else .Join_Queue
		bar.caption[2] = "JOIN MATES"
		bar.enabled[2] = can_ssm
		bar.primary[2] = can_ssm
		bar.action[2] = .Join_SSM
		bar.caption[3] = "GATHER MENU"
		bar.enabled[3] = true
		bar.primary[3] = false
		bar.action[3] = .Gather_Menu
	} else {
		bar.title = "MINI-GAME  ·  WAITING ROOM"
		bar.button_count = 3
		bar.caption[0] = "LEAVE DEATHMATCH" if state.dm_joined else "JOIN DEATHMATCH"
		bar.enabled[0] = true
		bar.primary[0] = !state.dm_joined
		bar.action[0] = .Leave_Deathmatch if state.dm_joined else .Join_Deathmatch
		bar.caption[1] = "JOIN MATES"
		bar.enabled[1] = can_ssm
		bar.primary[1] = can_ssm
		bar.action[1] = .Join_SSM
		bar.caption[2] = "GATHER MENU"
		bar.enabled[2] = true
		bar.primary[2] = false
		bar.action[2] = .Gather_Menu
	}
	widths: [4]f32
	switch bar.kind {
	case .Deathmatch: widths = {134, 150, 86, 102}
	case .Waiting:    widths = {150, 96, 112, 0}
	}
	total := GATHER_DM_BAR_GAP * f32(bar.button_count - 1)
	for i in 0 ..< bar.button_count do total += widths[i]
	bx := bar.x + (bar.w - total) / 2
	for i in 0 ..< bar.button_count {
		bar.button[i] = {bx, bar.y + 40, widths[i], 32}
		bar.hint[i] = gather_bar_hint(match, bar.action[i])
		bx += widths[i] + GATHER_DM_BAR_GAP
	}
	return
}

@(private = "file")
gather_bar_hint :: proc(match: ^Match, action: Gather_Bar_Action) -> string {
	command: string
	switch action {
	case .Join_Queue, .Leave_Queue:          command = "lobby_queue"
	case .Join_Deathmatch, .Leave_Deathmatch: command = "lobby_dm"
	case .Join_SSM:                          command = "lobby_mates"
	case .Gather_Menu:                       command = "lobby_menu"
	}
	keys := input.binds_of(match.config.binds, res.DEFAULT_BINDS[:], command)
	if keys[0] == "" do return ""
	return strings.to_upper(keys[0], context.temp_allocator)
}

// The lobby bar's actions, shared by its buttons and the lobby_* key commands.
gather_toggle_deathmatch :: proc(match: ^Match) {
	if match.mode != .Online || match.line == nil || !match.line.gather_known do return
	state := &match.line.gather
	if state.phase != .Idle do return
	online.line_gather_action(match.line, .Leave_Deathmatch if state.dm_joined else .Join_Deathmatch)
}

gather_toggle_queue :: proc(match: ^Match) {
	if match.mode != .Online || match.line == nil || !match.line.gather_known do return
	state := &match.line.gather
	if state.phase != .Idle do return
	pui := online.gather_party_ui(state, &match.line.gather_party, match.line.gather_party_known, u8(match.me), match.line.hello.token.length > 0)
	if pui.queue_leave {
		online.line_gather_action(match.line, .Leave_Queue)
	} else if pui.queue_enabled {
		online.line_gather_action(match.line, .Join_Queue)
	}
}

gather_toggle_mates :: proc(match: ^Match) {
	if match.mode != .Online || match.line == nil || !match.line.gather_known do return
	if match.line.gather.phase != .Idle do return
	role, _ := online.ssm_role_of(&match.line.ssm, u8(match.me))
	if role != .None {
		online.line_ssm_action(match.line, .Leave)
		return
	}
	signed_in := match.line.hello.token.length > 0
	can_join, _ := online.ssm_can_join(&match.line.ssm, match.line.ssm_known, u8(match.me), signed_in)
	if can_join do online.line_ssm_action(match.line, .Join)
}

gather_open_menu :: proc(match: ^Match) {
	if match.mode == .Online do match.request = Open_Settings{gather = true}
}

// Whether the mini-game bar is on screen for this match: the gather is idle (waiting room
// or deathmatch) and the SSM overlay has not taken the screen.
gather_bar_shown :: proc(match: ^Match) -> bool {
	if match.mode != .Online || match.line == nil || !match.line.gather_known do return false
	if !match.config.interface.lobby_bar do return false
	if match.line.gather.phase != .Idle || ssm_overlay_active(match) do return false
	return true
}

// Where the invitation bar sits: under the lobby bar when it is shown, otherwise at
// the top of the screen where the bar would have been.
@(private = "file")
gather_invite_top :: proc(match: ^Match) -> f32 {
	top := GATHER_DM_BAR_Y
	if match.config.interface.lobby_bar do top += GATHER_DM_BAR_H + 4
	return top
}

// Where the HUD's chat console starts while the mini-game bar is up: below the bar and
// below an invitation bar when one is shown, so the bar never covers chat.
gather_bar_chat_top :: proc(match: ^Match) -> f32 {
	if !gather_bar_shown(match) do return 1
	if .Escape in match.hud.menus.open do return 1
	top := GATHER_DM_BAR_Y + GATHER_DM_BAR_H + 6
	if match.line.gather_party_known && match.line.gather_party.invite_count > 0 {
		pui := online.gather_party_ui(&match.line.gather, &match.line.gather_party, true, u8(match.me), match.line.hello.token.length > 0)
		il := gather_dm_invite_layout(match.camera.view.x, pui, gather_invite_top(match))
		if il.w > 0 do return il.y + il.h + 6
	}
	return top
}

// While a deathmatch round is under way the queue panel is put away, but a party
// invitation can still come (the waiting room stays idle): show it in a compact bar
// under the mini-game bar so it can be accepted or declined without leaving the game.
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

gather_dm_invite_layout :: proc(view_w: f32, pui: online.Gather_Party_UI, top: f32) -> (l: Gather_DM_Invite_Layout) {
	if !pui.has_invite do return
	l.w = clamp(view_w - 80, 440, 560)
	l.x = (view_w - l.w) / 2
	l.y = top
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

gather_accept_rect :: proc(view_w: f32) -> (x, y, w, h: f32) {
	w = clamp(view_w - 120, 430, 520)
	x = (view_w - w) / 2
	y, h = 80, 220
	return
}

gather_accept_button_rect :: proc(view_w: f32, decline: bool) -> (x, y, w, h: f32) {
	px, py, pw, _ := gather_accept_rect(view_w)
	w, h = 150, 34
	y = py + 168
	x = px + pw / 2 - 160 if !decline else px + pw / 2 + 10
	return
}

gather_accept_input :: proc(match: ^Match, state: ^net.Msg_Gather_State, point: [2]f32, view_w: f32) {
	if !state.queued do return
	if !state.accept_ready {
		x, y, w, h := gather_accept_button_rect(view_w, false)
		if gather_inside(point, x, y, w, h) {
			gather_take_click(match)
			online.line_gather_action(match.line, .Accept_Gather)
			return
		}
	}
	x, y, w, h := gather_accept_button_rect(view_w, true)
	if gather_inside(point, x, y, w, h) {
		gather_take_click(match)
		online.line_gather_action(match.line, .Decline_Gather)
	}
}

// The twenty-second acceptance popup before a public gather is sent to a worker. No
// teams are shown here: only the six queued names, the countdown and the two choices.
@(private = "file")
gather_draw_accept :: proc(match: ^Match, u: ^ui.Ui, view_w: f32) {
	state := match.line.gather
	x, y, w, h := gather_accept_rect(view_w)
	rlgl.DisableBackfaceCulling()
	defer rlgl.EnableBackfaceCulling()
	gather_modal_backdrop(u)
	gather_modal_box(u, x, y, w, h)
	gather_text_mid(u, ui.SECTION, "GATHER READY", x + w / 2, y + 12, ui.ACCENT)
	timer := fmt.tprintf("0:%02d", state.vote_seconds)
	gather_text_right(u, ui.BOLD, timer, x + w - 14, y + 10, ui.WARN if state.vote_seconds <= 5 else ui.TEXT)
	gather_text_mid_fit(u, ui.BODY, "All six players must accept. Teams stay hidden until the map vote.", x + w / 2, y + 38, w - 28, ui.MUTED)
	// The six queued names, safely no teams.
	col_w := (w - 40) / 2
	// lay the six names in two columns of three
	for i in 0 ..< net.GATHER_ROSTER_MAX {
		name := utils.short_string_text(&state.queue_names[i])
		if name == "" do continue
		col := i %% 2
		row := i / 2
		text := fmt.tprintf("%d. %s", i + 1, name)
		ui.write(u, ui.BODY, gather_fit(u, ui.BODY, text, col_w), {x + 20 + f32(col) * (col_w + 8), y + 64 + f32(row) * 24}, ui.TEXT)
	}
	status := fmt.tprintf("ACCEPTED %d/6", int(state.accept_count))
	gather_text_mid(u, ui.TINY, status, x + w / 2, y + 142, ui.TEXT if state.accept_ready else ui.MUTED)
	accept := state.queued && !state.accept_ready
	ax, ay, aw, ah := gather_accept_button_rect(view_w, false)
	gather_button_style(u, ax, ay, aw, ah, "ACCEPT" if accept else "ACCEPTED", accept, false, accept)
	dx, dy, dw, dh := gather_accept_button_rect(view_w, true)
	gather_button_style(u, dx, dy, dw, dh, "DECLINE", false, false, state.queued)
	gather_draw_pointer(match, u)
}

gather_vote_rect :: proc(view_w: f32) -> (x, y, w, h: f32) {
	w = clamp(view_w - 110, 440, 600)
	x = (view_w - w) / 2
	y, h = 26, 424
	return
}

gather_vote_roster_top :: proc(view_w: f32) -> f32 {
	_, y, _, _ := gather_vote_rect(view_w)
	return y + 74
}

gather_vote_button_rect :: proc(view_w: f32, index: int) -> (x, y, w, h: f32) {
	px, py, pw, _ := gather_vote_rect(view_w)
	colw := (pw - 48) / 3
	x = px + 12 + f32(index %% 3) * (colw + 12)
	y = py + 170 + f32(index / 3) * 34
	w, h = colw, 26
	return
}

// The maps still in this vote, in the order they are shown and numbered (1..N, up to
// 15). The buttons and the hotkeys both go through this list, so a filtered
// candidate set keeps its displayed numbers and hotkeys in step.
gather_vote_visible :: proc(state: ^net.Msg_Gather_State) -> (pool: [net.GATHER_POOL_MAX]int, count: int) {
	for i in 0 ..< net.GATHER_POOL_MAX {
		if state.candidates & (u16(1) << uint(i)) != 0 {
			pool[count] = i
			count += 1
		}
	}
	return
}

// Maps 1 and 2 are one team's vote. If no team has two wins after them, map 3 is the
// all-six vote from the same pool, with maps 1 and 2 removed.
gather_vote_all :: proc(state: ^net.Msg_Gather_State) -> bool {
	return state.phase == .Vote && state.map_number == 3
}

gather_vote_eligible :: proc(state: ^net.Msg_Gather_State) -> bool {
	if state.phase != .Vote do return false
	if gather_vote_all(state) do return state.my_team != .None
	return state.my_team == state.vote_team
}

// The key pressed this frame, as the map number it stands for: 1..9, 0 for the tenth,
// then Q/W/E/R/T for maps 11..15. Keypad digits count too.
gather_vote_number_of_digit :: proc(digit: int) -> int {
	return 10 if digit == 0 else digit
}

gather_vote_key_label :: proc(index: int) -> string {
	switch index {
	case 0 ..= 8: return fmt.tprintf("%d", index + 1)
	case 9: return "0"
	case 10: return "Q"
	case 11: return "W"
	case 12: return "E"
	case 13: return "R"
	case 14: return "T"
	}
	return ""
}

@(private = "file")
gather_vote_number_key :: proc() -> (number: int, pressed: bool) {
	for digit in 0 ..= 9 {
		top := rl.KeyboardKey(int(rl.KeyboardKey.ZERO) + digit)
		pad := rl.KeyboardKey(int(rl.KeyboardKey.KP_0) + digit)
		if rl.IsKeyPressed(top) || rl.IsKeyPressed(pad) {
			return gather_vote_number_of_digit(digit), true
		}
	}
	letters := [5]rl.KeyboardKey{.Q, .W, .E, .R, .T}
	for key, i in letters {
		if rl.IsKeyPressed(key) do return 11 + i, true
	}
	return 0, false
}

gather_vote_for_number :: proc(state: ^net.Msg_Gather_State, number: int) -> (pool_index: int, ok: bool) {
	pool, count := gather_vote_visible(state)
	index := number - 1
	if index < 0 || index >= count do return 0, false
	return pool[index], true
}

@(private = "file")
gather_vote_key :: proc(match: ^Match, state: ^net.Msg_Gather_State) -> bool {
	if !gather_vote_eligible(state) do return false
	number, pressed := gather_vote_number_key()
	if !pressed do return false
	pool_index, ok := gather_vote_for_number(state, number)
	if !ok do return false
	online.line_gather_action(match.line, .Vote, u8(pool_index))
	return true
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

// A click on a panel control is the UI's: it doesn't fire the gun on the same press.
@(private = "file")
gather_take_click :: proc(match: ^Match) {
	match.input.clicked = true
	match.input.pressed -= {.Fire}
}

// Called after the frame's keys are gathered; only the queue and map-vote panels have
// targets. While a map is played the panel is a scoreboard, so it never takes a click.
gather_panel_input :: proc(match: ^Match) {
	if match.mode != .Online || match.line == nil do return
	// While SSM runs, the fighting overlay has the whole screen and its own buttons.
	if ssm_overlay_active(match) {
		match.hud.scoreboard = false
		match.hud.stats = false
		if match.settings || hud.menus_any_open(&match.hud.menus) do return
		ssm_panel_input(match)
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
	if match.settings || hud.menus_any_open(&match.hud.menus) do return
	// 1..9, 0 and Q/W/E/R/T vote for the displayed map, same as a click.
	if match.line.gather.phase == .Vote && !prompt_up(match) && !match.radio.open {
		if gather_vote_key(match, &match.line.gather) do return
	}
	if !rl.IsMouseButtonPressed(.LEFT) || match.input.clicked do return
	state := match.line.gather
	point := match.input.cursor
	view_w := match.camera.view.x
	switch state.phase {
	case .Idle:
		// The compact mini-game bar (waiting room or deathmatch): its buttons, and a party
		// invitation's bar under it. The full queue/party management lives in the Gather
		// tab of the in-game menu (Esc → Settings → Gather).
		pui := online.gather_party_ui(&state, &match.line.gather_party, match.line.gather_party_known, u8(match.me), match.line.hello.token.length > 0)
		bar := gather_bar_layout(match, &state, pui, view_w)
		for i in 0 ..< bar.button_count {
			b := bar.button[i]
			if bar.enabled[i] && gather_inside(point, b.x, b.y, b.w, b.h) {
				gather_take_click(match)
				switch bar.action[i] {
				case .Join_Queue:      gather_toggle_queue(match)
				case .Leave_Queue:     gather_toggle_queue(match)
				case .Join_Deathmatch: gather_toggle_deathmatch(match)
				case .Leave_Deathmatch: gather_toggle_deathmatch(match)
				case .Join_SSM:       ssm_join(match)
				case .Gather_Menu:     gather_open_menu(match)
				}
				return
			}
		}
		if pui.has_invite {
			il := gather_dm_invite_layout(view_w, pui, gather_invite_top(match))
			if il.accept_enabled && gather_inside(point, il.accept_rect.x, il.accept_rect.y, il.accept_rect.w, il.accept_rect.h) {
				gather_take_click(match)
				online.line_gather_action(match.line, .Party_Accept, target = pui.invite.leader_slot)
				return
			}
			if gather_inside(point, il.decline_rect.x, il.decline_rect.y, il.decline_rect.w, il.decline_rect.h) {
				gather_take_click(match)
				online.line_gather_action(match.line, .Party_Decline)
				return
			}
		}
	case .Accept:
		gather_accept_input(match, &state, point, view_w)
	case .Vote:
		if !gather_vote_eligible(&state) do return
		pool, count := gather_vote_visible(&state)
		for n in 0 ..< count {
			x, y, w, h := gather_vote_button_rect(view_w, n)
			if gather_inside(point, x, y, w, h) {
				gather_take_click(match)
				online.line_gather_action(match.line, .Vote, u8(pool[n]))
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
	if ssm_overlay_active(match) do return // the SSM overlay is drawn in match_draw in its place
	if !match.line.gather_known do return
	if .Escape in match.hud.menus.open do return
	state := match.line.gather
	if state.phase != match.overlay_phase {
		match.overlay_phase = state.phase
		match.overlay_tick = match.game.world.tick
	}
	view_w := u.width
	switch state.phase {
	case .Idle:
		// The compact mini-game bar always shows the public queue and the mini-game
		// buttons; the full queue, friends, clan and mini-game management is in the
		// in-game menu's Gather tab (Esc → Settings → Gather).
		if match.config.interface.lobby_bar {
			pui := online.gather_party_ui(&state, &match.line.gather_party, match.line.gather_party_known, u8(match.me), match.line.hello.token.length > 0)
			bar := gather_bar_layout(match, &state, pui, view_w)
			gather_draw_bar(u, bar)
		}
		gather_draw_dm_invite(match, u, view_w, &state)
	case .Accept:
		gather_draw_accept(match, u, view_w)
	case .Vote:
		gather_draw_vote(match, u, view_w)
	case .Playing:
		// No score box at the top: the map-start countdown is drawn by the HUD's pause
		// layer (PAUSE_MAP_START), and the HUD carries the rest while the map is played.
	case .Between:
		gather_draw_between(match, u, view_w)
	case .Honour:
		gather_draw_honour(match, u, &state)
	case .Results:
		gather_draw_stats(match, u, &state)
	}
	if state.phase == .Accept || state.phase == .Vote || state.phase == .Honour || state.phase == .Results {
		gather_overlay_veil(u, gather_overlay_fade(match))
	}
}

// The compact mini-game bar: the mini-game and its map/players, the public queue's
// state and player names, and its solid direct buttons with their keys.
@(private = "file")
gather_draw_bar :: proc(u: ^ui.Ui, bar: Gather_Bar) {
	ui.box(u, bar.x, bar.y, bar.w, bar.h, {10, 13, 21, 255}, ui.BORDER_HOT)
	qw := ui.width_of(u, ui.TINY, bar.queue_text)
	ui.write(u, ui.BOLD, gather_fit(u, ui.BOLD, bar.title, bar.w - 24 - qw - 10), {bar.x + 12, bar.y + 7}, ui.TEXT)
	ui.write(u, ui.TINY, bar.queue_text, {bar.x + bar.w - 12 - qw, bar.y + 10}, bar.queue_color)
	names := fmt.tprintf("QUEUE: %s", bar.queue_names) if bar.queue_names != "" else "QUEUE: EMPTY"
	ui.write(u, ui.BODY, gather_fit(u, ui.BODY, names, bar.w - 24), {bar.x + 12, bar.y + 22}, ui.ACCENT if bar.queue_names != "" else ui.MUTED)
	for i in 0 ..< bar.button_count {
		b := bar.button[i]
		gather_button_style(u, b.x, b.y, b.w, b.h, bar.caption[i], bar.primary[i], false, bar.enabled[i], bar.hint[i])
	}
	if bar.hide_hint != "" && bar.button_count > 0 {
		last := bar.button[bar.button_count - 1]
		avail := bar.x + bar.w - 12 - (last.x + last.w) - 6
		if avail > 20 {
			text := gather_fit(u, ui.TINY, fmt.tprintf("%s  HIDE", bar.hide_hint), avail)
			tw := ui.width_of(u, ui.TINY, text)
			ui.write(u, ui.TINY, text, {bar.x + bar.w - 12 - tw, bar.y + 53}, ui.MUTED)
		}
	}
}

// An invitation while a deathmatch round runs: one bar under the mini-game bar, with
// ACCEPT and DECLINE. Only the invitee sees it; the rest of the HUD stays the game's.
@(private = "file")
gather_draw_dm_invite :: proc(match: ^Match, u: ^ui.Ui, view_w: f32, state: ^net.Msg_Gather_State) {
	pui := online.gather_party_ui(state, &match.line.gather_party, match.line.gather_party_known, u8(match.me), match.line.hello.token.length > 0)
	if !pui.has_invite do return
	il := gather_dm_invite_layout(view_w, pui, gather_invite_top(match))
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

// A small microphone beside a player using voice: capsule, cradle, stem and base. Tinted
// green while frames are arriving, so the voting screen shows who is talking.
@(private = "file")
gather_draw_mic :: proc(u: ^ui.Ui, x, y: f32, color: rl.Color) {
	ui.rrect(u, x + 4, y, 4, 7, 2, color) // capsule
	ui.rect(u, x + 2, y + 4, x + 3, y + 9, color)
	ui.rect(u, x + 9, y + 4, x + 10, y + 9, color)
	ui.rrect(u, x + 2, y + 7, 8, 3, 1.5, color) // cradle
	ui.rect(u, x + 5, y + 9, x + 7, y + 12, color) // stem
	ui.rect(u, x + 3, y + 12, x + 9, y + 13, color) // base
}

// The two teams above the map vote: each captain marked, and a mic beside anyone sending
// voice right now.
@(private = "file")
gather_draw_vote_roster :: proc(u: ^ui.Ui, state: ^net.Msg_Gather_State, x, y, w: f32) {
	col_w := (w - 36) / 2
	for side_index in 0 ..< 2 {
		side := net.Gather_Side.Alpha if side_index == 0 else net.Gather_Side.Bravo
		cx := x + 14 + f32(side_index) * (col_w + 8)
		ui.write(u, ui.TINY, gather_team_name(side), {cx, y}, gather_side_color(side))
		row := 0
		for i in 0 ..< int(state.roster_count) {
			entry := &state.roster[i]
			if entry.team != side do continue
			if row >= 3 do break
			ry := y + 15 + f32(row) * 17
			name := utils.short_string_text(&entry.name)
			if entry.captain do name = fmt.tprintf("%s (C)", name)
			name_w := col_w - 16
			ui.write(u, ui.BOLD, gather_fit(u, ui.BOLD, name, name_w), {cx, ry}, ui.ACCENT if entry.captain else ui.TEXT)
			if entry.voice {
				gather_draw_mic(u, cx + col_w - 11, ry - 1, ui.GOOD)
			}
			row += 1
		}
	}
}

@(private = "file")
gather_draw_vote :: proc(match: ^Match, u: ^ui.Ui, view_w: f32) {
	state := match.line.gather
	x, y, w, h := gather_vote_rect(view_w)
	rlgl.DisableBackfaceCulling() // the modal's shapes are wound either way, as the menu's
	defer rlgl.EnableBackfaceCulling()
	gather_modal_backdrop(u)
	gather_modal_box(u, x, y, w, h)
	all_vote := gather_vote_all(&state)
	team := gather_team_name(state.vote_team)
	title := fmt.tprintf("%s VOTES ON MAP %d", team, state.map_number)
	title_color := gather_side_color(state.vote_team)
	if all_vote {
		title = fmt.tprintf("ALL SIX VOTE ON MAP %d", state.map_number)
		title_color = ui.ACCENT
	}
	ui.write(u, ui.SECTION, title, {x + 14, y + 12}, title_color)
	timer := fmt.tprintf("0:%02d", state.vote_seconds)
	gather_text_right(u, ui.BOLD, timer, x + w - 14, y + 10, ui.WARN if state.vote_seconds <= 10 else ui.TEXT)
	eligible := gather_vote_eligible(&state)
	if eligible {
		hint := "Click a map or press 1-9, 0, Q/W/E/R/T (15 maps) to vote; change it until time ends."
		if all_vote do hint = "All six players vote; the two played maps are out. Click a map or press 1-9, 0, Q/W/E/R/T."
		ui.write(u, ui.BODY, gather_fit(u, ui.BODY, hint, w - 28), {x + 14, y + 35}, ui.MUTED)
	} else if all_vote {
		line := "The six players are choosing map 3. You can follow the count."
		ui.write(u, ui.BODY, gather_fit(u, ui.BODY, line, w - 28), {x + 14, y + 35}, ui.MUTED)
	} else {
		line := fmt.tprintf("%s is choosing its map. You can follow the count.", team)
		ui.write(u, ui.BODY, gather_fit(u, ui.BODY, line, w - 28), {x + 14, y + 35}, ui.MUTED)
	}
	// The voted map numbers, grouped by team and drawn in the team's colour.
	pool, count := gather_vote_visible(&state)
	summary_y := y + 56
	sx := x + 14
	for side in ([2]net.Gather_Side{.Alpha, .Bravo}) {
		vote_counts := &state.votes_alpha if side == .Alpha else &state.votes_bravo
		summary := strings.builder_make(context.temp_allocator)
		for n in 0 ..< count {
			mi := pool[n]
			for _ in 0 ..< int(vote_counts[mi]) {
				if strings.builder_len(summary) > 0 do strings.write_string(&summary, " ")
				strings.write_string(&summary, gather_vote_key_label(n))
			}
		}
		if strings.builder_len(summary) == 0 do continue
		text := fmt.tprintf("%s %s", gather_team_name(side), strings.to_string(summary))
		ui.write(u, ui.TINY, text, {sx, summary_y}, gather_side_color(side))
		sx += ui.width_of(u, ui.TINY, text) + 18
		if sx > x + w - 40 do break
	}
	gather_draw_vote_roster(u, &state, x, gather_vote_roster_top(view_w), w)
	for n in 0 ..< count {
		i := pool[n]
		bx, by, bw, bh := gather_vote_button_rect(view_w, n)
		chosen := int(state.my_vote) == i + 1
		team_color := gather_side_color(state.vote_team if !all_vote else .None)
		if all_vote {
			if state.votes_alpha[i] > state.votes_bravo[i] {
				team_color = ui.ACCENT
			} else if state.votes_bravo[i] > state.votes_alpha[i] {
				team_color = GATHER_BLUE
			} else {
				team_color = ui.MUTED
			}
		}
		fill, border := ui.CONTROL, ui.BORDER_HOT if eligible else ui.BORDER
		if chosen {
			fill, border = ui.with_alpha(team_color, 48), team_color
		}
		ui.box(u, bx, by, bw, bh, fill, border)
		// The number on the left of the map's button, in its voting/leading team colour.
		badge := f32(18)
		bx_badge, by_badge := bx + 5, by + (bh - badge) / 2
		badge_fill := team_color if team_color != ui.MUTED else ui.CONTROL_HOT
		badge_text: rl.Color = {255, 255, 255, 255} if eligible else ui.MUTED
		ui.rrect(u, bx_badge, by_badge, badge, badge, 3, badge_fill)
		number := gather_vote_key_label(n)
		gather_text_mid(u, ui.TINY, number, bx_badge + badge / 2, by_badge + (badge - ui.height_of(u, ui.TINY)) / 2, badge_text)
		name := ""
		if i < int(match.line.gather_pool.count) {
			name = gather_map_title(utils.short_string_text(&match.line.gather_pool.maps[i]))
		}
		name_x := bx + 5 + badge + 6
		name_w := (bx + bw - 9 - (46 if all_vote else 26)) - name_x
		ui.write(u, ui.BOLD, gather_fit(u, ui.BOLD, name, name_w), {name_x, by + (bh - ui.height_of(u, ui.BOLD)) / 2}, ui.TEXT if eligible else ui.MUTED)
		if all_vote {
			// Alpha's and Bravo's counts, grouped by team colour, side by side.
			ac := state.votes_alpha[i]
			bc := state.votes_bravo[i]
			bt := fmt.tprintf("B%d", int(bc))
			at := fmt.tprintf("A%d", int(ac))
			gather_text_right(u, ui.BODY, bt, bx + bw - 9, by + (bh - ui.height_of(u, ui.BODY)) / 2, GATHER_BLUE if bc > 0 else ui.FAINT)
			gather_text_right(u, ui.BODY, at, bx + bw - 9 - ui.width_of(u, ui.BODY, bt) - 5, by + (bh - ui.height_of(u, ui.BODY)) / 2, ui.ACCENT if ac > 0 else ui.FAINT)
		} else {
			votes := state.votes[i]
			vote_text := fmt.tprintf("%d", votes)
			gather_text_right(u, ui.BODY, vote_text, bx + bw - 9, by + (bh - ui.height_of(u, ui.BODY)) / 2, team_color if votes > 0 else ui.FAINT)
		}
	}
	// A compact explanation of the tie rule, beneath the list.
	ui.write(u, ui.TINY, "Most votes wins. The team captain breaks a tie.", {x + 14, y + h - 22}, ui.FAINT)
	gather_draw_pointer(match, u)
}

@(private = "file")
gather_draw_between :: proc(match: ^Match, u: ^ui.Ui, view_w: f32) {
	state := match.line.gather
	x, y, w, h := gather_between_rect(view_w)
	rlgl.DisableBackfaceCulling() // the modal's shapes are wound either way, as the menu's
	defer rlgl.EnableBackfaceCulling()
	gather_modal_backdrop(u)
	gather_modal_box(u, x, y, w, h)
	gather_text_mid(u, ui.SECTION, fmt.tprintf("DECIDER  ·  STARTS IN %d", state.vote_seconds), view_w / 2, y + 12, ui.WARN)
	name := "—"
	if state.map_number >= 1 && state.map_number <= 3 {
		name = gather_map_title(utils.short_string_text(&state.map_names[state.map_number - 1]))
	}
	gather_text_mid(u, ui.BOLD, name, view_w / 2, y + 34, ui.TEXT)
	gather_text_mid(u, ui.BODY, "Random, from the maps neither team picked.", view_w / 2, y + 58, ui.MUTED)
	gather_draw_pointer(match, u)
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
	ui.rect(u, 0, 0, view_w, ui.VIEW_HEIGHT, {8, 10, 17, GATHER_OVERLAY_MAX_ALPHA}) // the full screen, over the HUD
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
	rounds: u32,
	rating: u16,
	rating_sum, players: u32,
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
		rounds  = u32(max(int(e.rounds), 1)),
		rating  = e.rating,
		rating_sum = u32(e.rating),
		players = 1,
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
	if s.rounds > total.rounds do total.rounds = s.rounds
	total.rating_sum += s.rating_sum
	total.players += s.players
	if total.players > 0 do total.rating = u16(total.rating_sum / total.players)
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

@(private = "file")
gather_avg1_text :: proc(value, rounds: u32) -> string {
	return fmt.tprintf("%.1f", f32(value) / f32(max(rounds, 1)))
}

@(private = "file")
gather_avg_int_text :: proc(value, rounds: u32) -> string {
	return fmt.tprintf("%d", int(f32(value) / f32(max(rounds, 1)) + 0.5))
}

// The stats table's columns, anchored from the panel's right edge so a narrow view keeps
// every number and a wide one gives the names room.
@(private = "file")
Stats_Cols :: struct {
	name_x, name_w: f32,
	score, k, d, a, kd: f32,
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
	right -= 60
	c.cap = right
	right -= 34
	c.taken = right
	right -= 44
	c.dealt = right
	right -= 44
	c.kd = right
	right -= 38
	c.a = right
	right -= 26
	c.d = right
	right -= 28
	c.k = right
	right -= 28
	c.score = right
	right -= 42
	c.name_x = x + 12
	c.name_w = max(right - c.name_x, 40)
	return
}

@(private = "file")
gather_draw_stats_values :: proc(u: ^ui.Ui, cols: Stats_Cols, y: f32, style: ui.Style, color: rl.Color, s: Gather_Stats) {
	score := "—"
	if s.rating > 0 do score = fmt.tprintf("%.1f", f32(s.rating) / 10)
	gather_text_right(u, style, score, cols.score, y, color)
	gather_text_right(u, style, gather_avg1_text(s.kills, s.rounds), cols.k, y, color)
	gather_text_right(u, style, gather_avg1_text(s.deaths, s.rounds), cols.d, y, color)
	gather_text_right(u, style, gather_avg1_text(s.assists, s.rounds), cols.a, y, color)
	gather_text_right(u, style, gather_kd_text(s.kills, s.deaths), cols.kd, y, color)
	gather_text_right(u, style, gather_avg_int_text(s.dealt, s.rounds), cols.dealt, y, color)
	gather_text_right(u, style, gather_avg_int_text(s.taken, s.rounds), cols.taken, y, color)
	gather_text_right(u, style, gather_avg1_text(s.cap, s.rounds), cols.cap, y, color)
	gather_text_right(u, style, fmt.tprintf("%.1f/%.1f", f32(s.grab) / f32(max(s.rounds, 1)), f32(s.ret) / f32(max(s.rounds, 1))), cols.grab, y, color)
	gather_text_right(u, style, gather_acc_text(s.hs, s.hit), cols.hs, y, color)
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
	ui.box(u, x, y, w, h, {12, 15, 24, GATHER_OVERLAY_MAX_ALPHA}, ui.BORDER_HOT)
	wins := state.alpha_wins if team == .Alpha else state.bravo_wins
	ui.write(u, ui.BOLD, fmt.tprintf("%s  ·  %d", gather_team_name(team), wins), {x + 12, y + 8}, gather_side_color(team))

	cols := gather_stats_cols(x, w)
	hy := y + 29
	ui.write(u, ui.TINY, "PLAYER", {cols.name_x, hy}, ui.FAINT)
	gather_text_right(u, ui.TINY, "SCORE", cols.score, hy, ui.FAINT)
	gather_text_right(u, ui.TINY, "K", cols.k, hy, ui.FAINT)
	gather_text_right(u, ui.TINY, "D", cols.d, hy, ui.FAINT)
	gather_text_right(u, ui.TINY, "A", cols.a, hy, ui.FAINT)
	gather_text_right(u, ui.TINY, "K/D", cols.kd, hy, ui.FAINT)
	gather_text_right(u, ui.TINY, "DMG", cols.dealt, hy, ui.FAINT)
	gather_text_right(u, ui.TINY, "TKN", cols.taken, hy, ui.FAINT)
	gather_text_right(u, ui.TINY, "CAP", cols.cap, hy, ui.FAINT)
	gather_text_right(u, ui.TINY, "GRAB/RET", cols.grab, hy, ui.FAINT)
	gather_text_right(u, ui.TINY, "HS%", cols.hs, hy, ui.FAINT)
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
	ui.rect(u, 0, 0, view_w, ui.VIEW_HEIGHT, {8, 10, 17, GATHER_OVERLAY_MAX_ALPHA}) // the full screen, over the HUD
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
	legend := "Every stat is an average per map, except HON/DIS totals. SCORE is the 1-10 soldat-stats-web rating (damage + objective lanes). DMG/TKN effective damage  ·  GRAB/RET per map  ·  HS% headshot hits/hits  ·  ACC shots hit/fired"
	gather_text_mid_fit(u, ui.TINY, legend, view_w / 2, 428, view_w - 2 * m, ui.FAINT)
	rlgl.EnableBackfaceCulling()
}
