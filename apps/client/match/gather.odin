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
import "../queue"
import "../sound"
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
GATHER_RED :: rl.Color{222, 54, 54, 255}
GATHER_BLUE_HOT :: rl.Color{128, 190, 255, 255}
GATHER_RED_HOT :: rl.Color{255, 96, 96, 255}
GATHER_VOTE_COUNT :: rl.Color{255, 255, 255, 255}
GATHER_BUTTON_FILL :: rl.Color{44, 62, 96, 255}
GATHER_BUTTON_EDGE :: rl.Color{108, 143, 204, 255}
GATHER_BUTTON_FILL_HOT :: rl.Color{58, 82, 126, 255}
GATHER_BUTTON_EDGE_HOT :: rl.Color{196, 222, 255, 255}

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

// The public queue's limbo popup in the waiting room: whether it is up, and whether the
// player was in limbo as of the last frame (so entering it opens the popup once, and
// leaving the deathmatch or Super Soldat Mates brings it back).
Gather_Limbo :: struct {
	open:       bool,
	was_active: bool,
}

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
	case .Alpha: return GATHER_RED
	case .Bravo: return GATHER_BLUE
	case .Draw:  return ui.WARN
	case .None:  return ui.MUTED
	}
	return ui.MUTED
}

gather_side_hot_color :: proc(side: net.Gather_Side) -> rl.Color {
	switch side {
	case .Alpha: return GATHER_RED_HOT
	case .Bravo: return GATHER_BLUE_HOT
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
	ui.rect(u, 0, 0, u.width, ui.VIEW_HEIGHT, {0, 0, 0, 40})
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

// A gather panel button. `hovered` (the cursor over it, from the match's cursor) lights
// its label and edges so hoverable controls read as controls; disabled, chosen and
// primary states keep their own look.
@(private = "file")
gather_button_style :: proc(u: ^ui.Ui, x, y, w, h: f32, label: string, primary, chosen, enabled, hovered: bool, hint := "") {
	fill, border, text := ui.CONTROL, ui.BORDER_HOT, ui.TEXT
	if chosen {
		fill, border, text = ui.ACCENT_SOFT, ui.ACCENT, ui.TEXT
		if hovered && enabled do border, text = ui.ACCENT_HOT, ui.ACCENT_HOT
	} else if !enabled {
		fill, border, text = {30, 34, 44, 255}, ui.DISABLED_EDGE, ui.FAINT
	} else if primary {
		fill, border, text = ui.ACCENT, ui.ACCENT_HOT, ui.TEXT
		if hovered do fill, border, text = ui.ACCENT_HOT, {255, 208, 158, 255}, {255, 255, 255, 255}
	} else {
		fill, border, text = GATHER_BUTTON_FILL, GATHER_BUTTON_EDGE, ui.TEXT
		if hovered do fill, border, text = GATHER_BUTTON_FILL_HOT, GATHER_BUTTON_EDGE_HOT, ui.ACCENT_HOT
	}
	ui.box(u, x, y, w, h, fill, border)
	if hint != "" {
		label_h := ui.height_of(u, ui.BOLD)
		hint_h := ui.height_of(u, ui.TINY)
		cy := y + (h - label_h - hint_h - 1) / 2
		gather_text_mid(u, ui.BOLD, label, x + w / 2, cy, text)
		gather_text_mid(u, ui.TINY, hint, x + w / 2, cy + label_h + 1, ui.with_alpha(ui.TEXT, 190))
	} else {
		cy := y + (h - ui.height_of(u, ui.BOLD)) / 2
		gather_text_mid(u, ui.BOLD, label, x + w / 2, cy, text)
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
		fill, border, text = ui.CONTROL_HOT, ui.BORDER_HOT, ui.ACCENT_HOT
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
	can_ssm := signed_in // the dedicated SSM server takes signed-in players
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
		bar.title = "GATHER QUEUE"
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
	if state.dm_joined {
		online.line_gather_action(match.line, .Leave_Deathmatch)
		return
	}
	// The gather server no longer hosts the waiting deathmatch: open the dedicated one,
	// keeping the gather queue line and its place.
	match.request = Play_Waiting{game = .Deathmatch}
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
	// JOIN MATES opens the dedicated Super Soldat Mates server; the gather queue stays.
	if match.line.hello.token.length > 0 do match.request = Play_Waiting{game = .Ssm}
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
@(private = "package")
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
	return "-"
}

gather_accept_rect :: proc(view_w: f32) -> (x, y, w, h: f32) {
	w = clamp(view_w - 120, 430, 520)
	x = (view_w - w) / 2
	y, h = 52, 276
	return
}

gather_accept_button_rect :: proc(view_w: f32, decline: bool) -> (x, y, w, h: f32) {
	px, py, pw, _ := gather_accept_rect(view_w)
	w, h = 150, 34
	y = py + 222
	x = px + pw / 2 - 160 if !decline else px + pw / 2 + 10
	return
}

gather_accept_player_name :: proc(state: ^net.Msg_Gather_State, index: int) -> string {
	if index < 0 || index >= net.GATHER_ROSTER_MAX do return ""
	return utils.short_string_text(&state.queue_names[index])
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

// The twenty-second acceptance popup before any gather starts (standalone, friends or
// clan). Only the six queued players see it, and no team is shown while they decide.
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
	gather_text_mid_fit(u, ui.BODY, "All six must accept to start; DECLINE leaves the queue.", x + w / 2, y + 38, w - 28, ui.MUTED)
	for i in 0 ..< net.GATHER_ROSTER_MAX {
		name := gather_accept_player_name(&state, i)
		if name == "" do continue
		row_y := y + 62 + f32(i) * 19
		fill := rl.Color{17, 21, 31, GATHER_OVERLAY_MAX_ALPHA}
		border, text_color := ui.BORDER, ui.TEXT
		if state.queue_accepts[i] {
			fill = {63, 129, 91, GATHER_OVERLAY_MAX_ALPHA}
			border = {63, 129, 91, 255}
		}
		ui.box(u, x + 20, row_y, w - 40, 18, fill, border)
		gather_text_mid_fit(u, ui.BODY, name, x + w / 2, row_y + 2, w - 52, text_color)
	}
	status := fmt.tprintf("ACCEPTED %d/6", int(state.accept_count))
	gather_text_mid(u, ui.TINY, status, x + w / 2, y + 180, ui.TEXT if state.accept_ready else ui.MUTED)
	accept := state.queued && !state.accept_ready
	point := match.input.cursor
	ax, ay, aw, ah := gather_accept_button_rect(view_w, false)
	gather_button_style(u, ax, ay, aw, ah, "ACCEPT" if accept else "ACCEPTED", accept, false, accept, accept && gather_inside(point, ax, ay, aw, ah))
	dx, dy, dw, dh := gather_accept_button_rect(view_w, true)
	gather_button_style(u, dx, dy, dw, dh, "DECLINE", false, false, state.queued, state.queued && gather_inside(point, dx, dy, dw, dh))
	gather_draw_pointer(match, u)
}

gather_vote_rect :: proc(view_w: f32) -> (x, y, w, h: f32) {
	w = 392
	x = clamp(view_w - w - 23, 0, view_w - w)
	// The top clears the voice-channel notice's place (top-centre, 4..36) so entering
	// the team channel at the vote does not cover the vote's own heading.
	y, h = 60, 380
	return
}

gather_vote_roster_top :: proc(view_w: f32) -> f32 {
	_, y, _, _ := gather_vote_rect(view_w)
	return y + 92
}

gather_vote_button_rect :: proc(view_w: f32, index: int) -> (x, y, w, h: f32) {
	px, py, pw, _ := gather_vote_rect(view_w)
	colw := (pw - 48) / 3
	x = px + 12 + f32(index %% 3) * (colw + 12)
	y = py + 172 + f32(index / 3) * 38
	w, h = colw, 34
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

// A side's name in running text ("Alpha", "Bravo"), as the vote's sentences write it.
gather_vote_side_name :: proc(side: net.Gather_Side) -> string {
	switch side {
	case .Alpha: return "Alpha"
	case .Bravo: return "Bravo"
	case .Draw:  return "Draw"
	case .None:  return ""
	}
	return ""
}

// The map vote's heading: which map of the three it is and who is choosing it. Maps 1
// and 2 are a team's pick; map 3 is the all-six vote.
gather_vote_title :: proc(state: ^net.Msg_Gather_State) -> string {
	if gather_vote_all(state) do return fmt.tprintf("MAP %d OF 3 - ALL SIX PLAYERS VOTE", int(state.map_number))
	team := strings.to_upper(gather_vote_side_name(state.vote_team), context.temp_allocator)
	if team == "" do return fmt.tprintf("MAP %d OF 3 - CAPTAIN'S PICK", int(state.map_number))
	return fmt.tprintf("MAP %d OF 3 - %s'S PICK", int(state.map_number), team)
}

// Who may vote in this map's vote and the rule that decides it.
gather_vote_rule :: proc(state: ^net.Msg_Gather_State) -> string {
	if gather_vote_all(state) do return "All six players vote. The two played maps are out."
	team := gather_vote_side_name(state.vote_team)
	if team == "" do return "Only a team's players vote. Pick a map; most votes wins."
	return fmt.tprintf("Only %s votes. Pick a map; most votes wins.", team)
}

// How to vote, in terms of the key badges drawn on the map buttons; a watcher is told
// who is choosing instead.
gather_vote_hint :: proc(state: ^net.Msg_Gather_State) -> string {
	if gather_vote_eligible(state) {
		return "Press key badge to vote; change until time runs out."
	}
	if gather_vote_all(state) do return "You can follow the count; the six players choose map 3."
	if team := gather_vote_side_name(state.vote_team); team != "" {
		return fmt.tprintf("You can follow the count; only %s's votes count.", team)
	}
	return "You can follow the count."
}

// A map's votes in this vote: the voting team's on maps 1 and 2, both teams' together
// on map 3.
gather_vote_total :: proc(state: ^net.Msg_Gather_State, pool_index: int) -> int {
	if gather_vote_all(state) do return int(state.votes_alpha[pool_index]) + int(state.votes_bravo[pool_index])
	return int(state.votes[pool_index])
}

// The maps with the most votes right now, by pool index: the vote's current leaders.
// None of them when nobody has voted yet or the vote is not open.
gather_vote_leaders :: proc(state: ^net.Msg_Gather_State) -> (leaders: [net.GATHER_POOL_MAX]bool) {
	if state.phase != .Vote do return
	pool, count := gather_vote_visible(state)
	if count == 0 do return
	top := 0
	for n in 0 ..< count {
		if total := gather_vote_total(state, pool[n]); total > top do top = total
	}
	if top <= 0 do return
	for n in 0 ..< count {
		i := pool[n]
		if gather_vote_total(state, i) == top do leaders[i] = true
	}
	return
}

// A map button's readable vote count, whole words rather than letters: maps 1 and 2
// are one team's vote ("No votes yet", "1 vote", "2 votes"); map 3 names both teams
// ("Alpha 2 · Bravo 1") so neither has to be decoded.
gather_vote_tally_text :: proc(state: ^net.Msg_Gather_State, pool_index: int) -> string {
	if gather_vote_all(state) {
		return fmt.tprintf("Alpha %d · Bravo %d", int(state.votes_alpha[pool_index]), int(state.votes_bravo[pool_index]))
	}
	votes := int(state.votes[pool_index])
	if votes <= 0 do return "No votes yet"
	if votes == 1 do return "1 vote"
	return fmt.tprintf("%d votes", votes)
}

// One team's votes by map name for the summary, in the order the maps are shown:
// "Alpha: Guardian (2 votes), Mint (1 vote)". `map_names` are the gather pool's names,
// by pool index. A team that has not voted yet says so.
gather_vote_summary_text :: proc(state: ^net.Msg_Gather_State, side: net.Gather_Side, map_names: []string) -> string {
	name := gather_vote_side_name(side)
	if name == "" do return ""
	pool, count := gather_vote_visible(state)
	all_vote := gather_vote_all(state)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, name)
	strings.write_string(&b, ": ")
	shown := 0
	for n in 0 ..< count {
		i := pool[n]
		votes := 0
		if all_vote {
			votes = int(state.votes_alpha[i]) if side == .Alpha else int(state.votes_bravo[i])
		} else if state.vote_team == side || state.vote_team == .None {
			votes = int(state.votes[i])
		}
		if votes <= 0 do continue
		map_name := ""
		if i < len(map_names) do map_name = gather_map_title(map_names[i])
		if map_name == "" do map_name = fmt.tprintf("Map %d", n + 1)
		if shown > 0 do strings.write_string(&b, ", ")
		strings.write_string(&b, fmt.tprintf("%s (%d vote%s)", map_name, votes, "" if votes == 1 else "s"))
		shown += 1
	}
	if shown == 0 do strings.write_string(&b, "no votes yet")
	return strings.to_string(b)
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

// Whether the public queue's limbo popup is up over this match: the player is queued in
// limbo and no menu or settings page covers it.
match_limbo_popup_active :: proc(match: ^Match) -> bool {
	if match.mode != .Online || match.line == nil do return false
	if match.in_settings || match.settings do return false
	if hud.menus_any_open(&match.hud.menus) do return false
	return match.gather_limbo.open && online.line_gather_limbo(match.line)
}

// Once a frame: entering limbo opens the popup, leaving it closes it. Leaving the
// deathmatch or Super Soldat Mates while still queued enters limbo again and brings the
// popup back.
gather_limbo_tick :: proc(match: ^Match) {
	if match.mode != .Online || match.line == nil {
		match.gather_limbo = {}
		return
	}
	active := online.line_gather_limbo(match.line)
	if active && !match.gather_limbo.was_active do match.gather_limbo.open = true
	if !active do match.gather_limbo.open = false
	match.gather_limbo.was_active = active
}

// Escape closes the limbo popup instead of opening the escape menu.
gather_limbo_escape :: proc(match: ^Match) -> bool {
	if !match_limbo_popup_active(match) do return false
	match.gather_limbo.open = false
	return true
}

// Whether the twenty-second ACCEPT window is open for this player: it is modal, so no
// HUD menu opens over it (commands.odin) and main closes any open one as it starts.
gather_accept_modal :: proc(match: ^Match) -> bool {
	return match.mode == .Online && match.line != nil && online.line_gather_accepting(match.line)
}

// A click on the limbo popup: wait in the widget, join a mini-game, or put it away. Any
// click while it is up is the popup's, so none fires the gun.
@(private = "file")
gather_limbo_input :: proc(match: ^Match) {
	if !rl.IsMouseButtonPressed(.LEFT) || match.input.clicked do return
	gather_take_click(match)
	m := queue.limbo_model(match.line, true, true)
	l := queue.limbo_layout(&m, match.camera.view.x)
	c := queue.limbo_click(&m, &l, match.input.cursor)
	switch c.action {
	case .Wait_Widget:
		match.request = Wait_Widget{}
	case .Play_Mini_Game:
		match.gather_limbo.open = false
		switch c.game {
		case .Deathmatch, .Run, .Rope, .Ssm:
			match.request = Play_Waiting{game = c.game}
		case .None:
		}
	case .Dismiss:
		match.gather_limbo.open = false
	case .Accept, .Decline, .None:
	}
}

// The limbo popup drawn over everything else in the match (the HUD or the Super Soldat
// Mates screen), with the match's own pointer, since the system cursor is hidden there.
gather_limbo_draw :: proc(match: ^Match, u: ^ui.Ui) {
	if !match_limbo_popup_active(match) do return
	m := queue.limbo_model(match.line, true, true)
	l := queue.limbo_layout(&m, u.width)
	queue.limbo_draw(u, &m, &l, match.input.cursor)
	gather_draw_pointer(match, u)
}

// Called after the frame's keys are gathered; only the queue and map-vote panels have
// targets. While a map is played the panel is a scoreboard, so it never takes a click.
gather_panel_input :: proc(match: ^Match) {
	if match.mode != .Online || match.line == nil do return
	if match_limbo_popup_active(match) {
		gather_limbo_input(match)
		return
	}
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
				case .Join_SSM:       gather_toggle_mates(match)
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
	// The voice channel notice follows every online match: a gather's waiting room and
	// active channel, and a public CTF round's team-only play. A demo or an offline match
	// never reaches here, so neither shows it.
	voice_notice_update(match)
	if !match.line.gather_known {
		if .Escape not_in match.hud.menus.open do voice_notice_draw(match, u)
		return
	}

	if .Escape in match.hud.menus.open do return
	state := match.line.gather
	if state.phase != match.overlay_phase {
		match.overlay_phase = state.phase
		match.overlay_tick = match.game.world.tick
	}
	view_w := u.width
	accepting := state.phase == .Accept && online.line_gather_accepting(match.line)
	switch state.phase {
	case .Idle:
		// The compact mini-game bar always shows the public queue and the mini-game
		// buttons; the full queue, friends, clan and mini-game management is in the
		// in-game menu's Gather tab (Esc → Settings → Gather).
		if match.config.interface.lobby_bar {
			pui := online.gather_party_ui(&state, &match.line.gather_party, match.line.gather_party_known, u8(match.me), match.line.hello.token.length > 0)
			bar := gather_bar_layout(match, &state, pui, view_w)
			gather_draw_bar(u, bar, match.input.cursor)
		}
		gather_draw_dm_invite(match, u, view_w, &state)
	case .Accept:
		if accepting do gather_draw_accept(match, u, view_w)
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
	if accepting || state.phase == .Vote || state.phase == .Honour || state.phase == .Results {
		gather_overlay_veil(u, gather_overlay_fade(match))
	}
	voice_notice_draw(match, u) // over the overlay's fade, never taking a click or a key
}

gather_warning_tick :: proc(match: ^Match, sounds: ^sound.Sound) {
	if match.mode != .Online || match.line == nil do return
	state := &match.line.gather
	vote_seconds := u16(0)
	if state.phase == .Vote do vote_seconds = state.vote_seconds
	if vote_seconds <= 5 && vote_seconds > 0 && match.gather_vote_warning_seen != vote_seconds {
		sound.sound_flat(sounds, "signal.wav")
		match.gather_vote_warning_seen = vote_seconds
	} else if vote_seconds > 5 || state.phase != .Vote {
		match.gather_vote_warning_seen = 0
	}

	map_start_seconds := u8(0)
	if state.phase == .Playing && match.line.paused &&
	   match.line.pause_by_slot == net.PAUSE_MAP_START {
		map_start_seconds = u8(state.vote_seconds)
	}
	if map_start_seconds <= 5 && map_start_seconds > 0 &&
	   match.map_start_warning_seen != map_start_seconds {
		sound.sound_flat(sounds, "signal.wav")
		match.map_start_warning_seen = map_start_seconds
	} else if map_start_seconds > 5 || map_start_seconds == 0 {
		match.map_start_warning_seen = 0
	}

	pause_seconds := match.line.pause_resume_seconds
	if pause_seconds <= 5 && pause_seconds > 0 && match.pause_warning_seen != pause_seconds {
		sound.sound_flat(sounds, "signal.wav")
		match.pause_warning_seen = pause_seconds
	}

	auto_pause_seconds := match.line.pause_auto_resume_seconds
	if auto_pause_seconds <= 5 && auto_pause_seconds > 0 && match.pause_warning_seen != auto_pause_seconds {
		sound.sound_flat(sounds, "signal.wav")
		match.pause_warning_seen = auto_pause_seconds
	}
	if pause_seconds == 0 && auto_pause_seconds == 0 {
		match.pause_warning_seen = 0
	}
}

// The compact mini-game bar: the mini-game and its map/players, the public queue's
// state and player names, and its solid direct buttons with their keys.
@(private = "file")
gather_draw_bar :: proc(u: ^ui.Ui, bar: Gather_Bar, point: [2]f32) {
	ui.box(u, bar.x, bar.y, bar.w, bar.h, {10, 13, 21, 255}, ui.BORDER_HOT)
	qw := ui.width_of(u, ui.TINY, bar.queue_text)
	ui.write(u, ui.BOLD, gather_fit(u, ui.BOLD, bar.title, bar.w - 24 - qw - 10), {bar.x + 12, bar.y + 7}, ui.TEXT)
	ui.write(u, ui.TINY, bar.queue_text, {bar.x + bar.w - 12 - qw, bar.y + 10}, bar.queue_color)
	names := fmt.tprintf("QUEUE: %s", bar.queue_names) if bar.queue_names != "" else "QUEUE: EMPTY"
	ui.write(u, ui.BODY, gather_fit(u, ui.BODY, names, bar.w - 24), {bar.x + 12, bar.y + 22}, ui.ACCENT if bar.queue_names != "" else ui.MUTED)
	for i in 0 ..< bar.button_count {
		b := bar.button[i]
		hovered := bar.enabled[i] && gather_inside(point, b.x, b.y, b.w, b.h)
		gather_button_style(u, b.x, b.y, b.w, b.h, bar.caption[i], bar.primary[i], false, bar.enabled[i], hovered, bar.hint[i])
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
	point := match.input.cursor
	gather_button_style(u, a.x, a.y, a.w, a.h, "ACCEPT", il.accept_enabled, false, il.accept_enabled, il.accept_enabled && gather_inside(point, a.x, a.y, a.w, a.h))
	gather_button_style(u, d.x, d.y, d.w, d.h, "DECLINE", false, false, true, gather_inside(point, d.x, d.y, d.w, d.h))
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
	ui.rect(u, x + 14, y - 8, x + w - 14, y - 7, ui.BORDER_HOT)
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
			name_w := col_w - 16
			marker_w := f32(0)
			if entry.captain do marker_w = ui.width_of(u, ui.BOLD, "(C)") + 4
			name_w -= marker_w
			name = gather_fit(u, ui.BOLD, name, name_w)
			ui.write(u, ui.BOLD, name, {cx, ry}, ui.TEXT)
			name_end := cx + ui.width_of(u, ui.BOLD, name)
			if entry.captain {
				ui.write(u, ui.BOLD, "(C)", {name_end + 4, ry}, gather_side_color(side))
				name_end += marker_w
			}
			if entry.voice {
				gather_draw_mic(u, name_end + 4, ry - 1, ui.GOOD)
			}
			row += 1
		}
	}
	ui.rect(u, x + 14, y + 68, x + w - 14, y + 69, ui.BORDER_HOT)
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
	eligible := gather_vote_eligible(&state)
	point := match.input.cursor

	// The heading, in the voting side's colour (the all-six vote in the accent), and the
	// clock at its right.
	title_color := gather_side_color(state.vote_team)
	if all_vote || state.vote_team == .None do title_color = ui.ACCENT
	timer := fmt.tprintf("0:%02d", state.vote_seconds)
	timer_w := ui.width_of(u, ui.BOLD, timer)
	gather_text_right(u, ui.BOLD, timer, x + w - 14, y + 10, ui.WARN if state.vote_seconds <= 10 else ui.TEXT)
	title := gather_vote_title(&state)
	ui.write(u, ui.SECTION, gather_fit(u, ui.SECTION, title, w - 28 - timer_w - 12), {x + 14, y + 10}, title_color)
	// Who may vote, how the vote is decided, and how the key badges below work.
	ui.write(u, ui.BODY, gather_fit(u, ui.BODY, gather_vote_rule(&state), w - 28), {x + 14, y + 28}, ui.MUTED)
	ui.write(u, ui.TINY, gather_fit(u, ui.TINY, gather_vote_hint(&state), w - 28), {x + 14, y + 45}, ui.MUTED)

	// The vote by map name, in each side's colour: "Alpha: Guardian (2 votes), Mint
	// (1 vote)". Maps 1 and 2 show only the team that votes; map 3 shows both teams.
	pool, count := gather_vote_visible(&state)
	map_names: [net.GATHER_POOL_MAX]string
	for i in 0 ..< net.GATHER_POOL_MAX {
		if i < int(match.line.gather_pool.count) do map_names[i] = utils.short_string_text(&match.line.gather_pool.maps[i])
	}
	sides: [2]net.Gather_Side
	side_count := 0
	if all_vote || state.vote_team == .None {
		sides[0], sides[1] = .Alpha, .Bravo
		side_count = 2
	} else {
		sides[0] = state.vote_team
		side_count = 1
	}
	for k in 0 ..< side_count {
		side := sides[k]
		text := gather_vote_summary_text(&state, side, map_names[:])
		ui.write(u, ui.BODY, gather_fit(u, ui.BODY, text, w - 28), {x + 14, y + 63 + f32(k) * 15}, gather_side_color(side))
	}

	gather_draw_vote_roster(u, &state, x, gather_vote_roster_top(view_w), w)
	// Each map: a key badge that is only the hotkey hint, its name, the readable vote
	// count and a highlight for the leader and for my own vote.
	leaders := gather_vote_leaders(&state)
	role_side := state.vote_team
	if all_vote do role_side = state.my_team
	role_color := ui.ACCENT
	role_hot := ui.ACCENT_HOT
	if role_side == .Alpha || role_side == .Bravo {
		role_color = gather_side_color(role_side)
		role_hot = gather_side_hot_color(role_side)
	}
	for n in 0 ..< count {
		i := pool[n]
		bx, by, bw, bh := gather_vote_button_rect(view_w, n)
		chosen := int(state.my_vote) == i + 1
		leading := leaders[i]
		voted := !all_vote && int(state.votes[i]) > 0
		hovered := eligible && gather_inside(point, bx, by, bw, bh)
		fill, border := ui.CONTROL, ui.BORDER_HOT if eligible else ui.BORDER
		if voted do fill, border = ui.with_alpha(role_color, 28), role_color
		if leading do fill, border = ui.with_alpha(role_color, 28), role_color
		if hovered {
			if !chosen {
				fill, border = ui.CONTROL_HOT, role_color
			}
		}
		ui.box(u, bx, by, bw, bh, fill, border)

		// The key badge at the left: the key that votes for this map, as a keycap.
		badge := f32(16)
		badge_x, badge_y := bx + 6, by + 4
		badge_edge := ui.BORDER_HOT if eligible else ui.BORDER
		if leading || chosen do badge_edge = role_color
		if hovered do badge_edge = role_color
		ui.box_r(u, badge_x, badge_y, badge, badge, 3, ui.CONTROL_HOT, badge_edge)
		gather_text_mid(u, ui.TINY, gather_vote_key_label(n), badge_x + badge / 2, badge_y + (badge - ui.height_of(u, ui.TINY)) / 2, ui.TEXT if eligible else ui.MUTED)

		// The map's name and tally on one compact line.
		name := ""
		if i < int(match.line.gather_pool.count) {
			name = gather_map_title(utils.short_string_text(&match.line.gather_pool.maps[i]))
		}
		name_x := badge_x + badge + 6

		// Readable vote counts: whole words for a team's vote, both teams named in full
		// and white for the all-six vote; never "A2 B0".
		tally_w := f32(0)
		if all_vote {
			ac := int(state.votes_alpha[i])
			bc := int(state.votes_bravo[i])
			alpha_text := fmt.tprintf("Alpha %d", ac)
			bravo_text := fmt.tprintf("Bravo %d", bc)
			tally_w = ui.width_of(u, ui.TINY, alpha_text) + ui.width_of(u, ui.TINY, " · ") + ui.width_of(u, ui.TINY, bravo_text)
		} else {
			tally_w = ui.width_of(u, ui.TINY, gather_vote_tally_text(&state, i))
		}
		name_w := clamp(bx + bw - 8 - name_x, 0, bx + bw - name_x - 8)
		name = gather_fit(u, ui.TINY, name, name_w)
		ui.write(u, ui.TINY, name, {name_x, by + 5}, ui.TEXT if eligible || hovered else ui.MUTED)
		tally_x := name_x

		if all_vote {
			ac := int(state.votes_alpha[i])
			bc := int(state.votes_bravo[i])
			alpha_text := fmt.tprintf("Alpha %d", ac)
			ui.write(u, ui.TINY, alpha_text, {tally_x, by + 19}, GATHER_VOTE_COUNT if ac > 0 else ui.FAINT)
			tx := tally_x + ui.width_of(u, ui.TINY, alpha_text)
			ui.write(u, ui.TINY, " · ", {tx, by + 19}, ui.FAINT)
			tx += ui.width_of(u, ui.TINY, " · ")
			ui.write(u, ui.TINY, fmt.tprintf("Bravo %d", bc), {tx, by + 19}, GATHER_VOTE_COUNT if bc > 0 else ui.FAINT)
		} else {
			votes := int(state.votes[i])
			ui.write(u, ui.TINY, gather_fit(u, ui.TINY, gather_vote_tally_text(&state, i), bx + bw - 6 - name_x), {tally_x, by + 19}, GATHER_VOTE_COUNT if votes > 0 else ui.FAINT)
		}
		if chosen {
			tag := "YOUR VOTE"
			tag_style := ui.TINY
			tag_style.size *= 0.72
			tag_w := ui.width_of(u, tag_style, tag) + 6
			tag_h := f32(8)
			tag_x := bx + bw - tag_w - 3
			tag_y := by + 21 - (tag_h - ui.height_of(u, tag_style)) / 2
			ui.box_r(u, tag_x, tag_y, tag_w, tag_h, 3, ui.CONTROL_HOT, role_hot)
			gather_text_mid(u, tag_style, tag, tag_x + tag_w / 2, tag_y + (tag_h - ui.height_of(u, tag_style)) / 2, GATHER_VOTE_COUNT)
		}
	}
	// The rule that decides the map, beneath the list: the server draws a tie at random.
	tie_rule :: "Most votes wins. Ties are decided by the captain."
	ui.write(u, ui.TINY, gather_fit(u, ui.TINY, tie_rule, w - 28), {x + 14, y + h - 16}, ui.FAINT)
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
	name := "-"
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
	return name if name != "" else "-"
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
		subtitle = "Spectating - the players are choosing who to honour and dishonour."
	case state.honour_ready:
		subtitle = "Ready - waiting for the other players to finish choosing."
	case:
		subtitle = "Pick one player to honour and one to dishonour - both optional. Click a pick again to clear."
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
		ready_enabled := !state.honour_ready
		gather_button_style(u, rx, ry, rw, rh, "WAITING..." if state.honour_ready else "READY", ready_enabled, state.honour_ready, ready_enabled, ready_enabled && gather_inside(point, rx, ry, rw, rh))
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
	if fired == 0 do return "-"
	pct := min(int(f32(hits) * 100 / f32(fired) + 0.5), 100)
	return fmt.tprintf("%d%%", pct)
}

@(private = "file")
gather_avg1_text :: proc(value, rounds: u32) -> string {
	return fmt.tprintf("%.1f", f32(value) / f32(max(rounds, 1)))
}

@(private = "file")
gather_avg_k_text :: proc(value, rounds: u32) -> string {
	avg := f32(value) / f32(max(rounds, 1))
	if avg < 1000 do return fmt.tprintf("%d", int(avg + 0.5))
	return fmt.tprintf("%.1fk", avg / 1000)
}

// The stats table's columns, anchored from the panel's right edge so a narrow view keeps
// every number and a wide one gives the names room.
@(private = "file")
Stats_Cols :: struct {
	name_x, name_w: f32,
	score, k, d, a, kd: f32,
	dealt, taken:   f32,
	cap, grab:      f32,
	hs, hon:        f32,
}

@(private = "file")
gather_stats_cols :: proc(x, w: f32) -> (c: Stats_Cols) {
	right := x + w - 12
	c.hon = right
	right -= 48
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
	score := "-"
	if s.rating > 0 do score = fmt.tprintf("%.1f", f32(s.rating) / 10)
	gather_text_right(u, style, score, cols.score, y, color)
	gather_text_right(u, style, gather_avg1_text(s.kills, s.rounds), cols.k, y, color)
	gather_text_right(u, style, gather_avg1_text(s.deaths, s.rounds), cols.d, y, color)
	gather_text_right(u, style, gather_avg1_text(s.assists, s.rounds), cols.a, y, color)
	gather_text_right(u, style, gather_kd_text(s.kills, s.deaths), cols.kd, y, color)
	gather_text_right(u, style, gather_avg_k_text(s.dealt, s.rounds), cols.dealt, y, color)
	gather_text_right(u, style, gather_avg_k_text(s.taken, s.rounds), cols.taken, y, color)
	gather_text_right(u, style, gather_avg1_text(s.cap, s.rounds), cols.cap, y, color)
	gather_text_right(u, style, fmt.tprintf("%.1f/%.1f", f32(s.grab) / f32(max(s.rounds, 1)), f32(s.ret) / f32(max(s.rounds, 1))), cols.grab, y, color)
	gather_text_right(u, style, gather_acc_text(s.hs, s.hit), cols.hs, y, color)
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
			label := fmt.tprintf(" - %s", gather_team_name(result))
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
	legend := "Every stat is an average per map, except HON/DIS totals. SCORE is the 1-10 soldat-stats-web rating (damage + objective lanes). DMG/TKN effective damage in thousands  ·  GRAB/RET per map  ·  HS% headshot hits/hits"
	gather_text_mid_fit(u, ui.TINY, legend, view_w / 2, 428, view_w - 2 * m, ui.FAINT)
	rlgl.EnableBackfaceCulling()
}
