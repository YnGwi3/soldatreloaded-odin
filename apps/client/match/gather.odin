package match

import "core:fmt"
import "core:strings"

import rl "vendor:raylib"

import sim "../../../core/game"
import net "../../../core/network"
import "../../../core/utils"
import "../hud"
import "../online"
import "../ui"

// The gather panel, drawn over the HUD while connected to a gather server: the queue,
// the team map vote, the series score and (briefly) the result. It is deliberately a
// plain panel rather than a HUD menu: the map vote is the one thing every player has to
// find at once, and the vote candidates are clickable wherever the cursor is.
//
//   match/gather.odin   this: the panel, its hit boxes and the clicks that send actions

GATHER_PANEL_H :: f32(ui.VIEW_HEIGHT)
GATHER_VIEW_Y :: f32(480)

GATHER_BLUE :: rl.Color{84, 150, 255, 255}

GATHER_DM_BUTTON_W :: 136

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

// ---------------------------------------------------------------------------------
// Geometry, shared by drawing and clicks (all in HUD units)

gather_queue_rect :: proc(view_w: f32) -> (x, y, w, h: f32) {
	w = clamp(view_w - 180, 320, 430)
	x = (view_w - w) / 2
	y, h = 64, 88
	return
}

gather_queue_button_rect :: proc(view_w: f32) -> (x, y, w, h: f32) {
	px, py, pw, _ := gather_queue_rect(view_w)
	return px + pw - 124, py + 15, 110, 24
}

gather_queue_dm_button_rect :: proc(view_w: f32) -> (x, y, w, h: f32) {
	px, py, pw, _ := gather_queue_rect(view_w)
	return px + pw - 14 - GATHER_DM_BUTTON_W, py + 52, GATHER_DM_BUTTON_W, 24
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

gather_results_rect :: proc(view_w: f32) -> (x, y, w, h: f32) {
	w, h = 420, 122
	x, y = (view_w - w) / 2, 76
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
		xd, yd, wd, hd := gather_queue_dm_button_rect(view_w)
		if gather_inside(point, xd, yd, wd, hd) {
			if state.dm_joined {
				online.line_gather_action(match.line, .Leave_Deathmatch)
			} else {
				online.line_gather_action(match.line, .Join_Deathmatch)
			}
			return
		}
		x, y, w, h := gather_queue_button_rect(view_w)
		if gather_inside(point, x, y, w, h) {
			if state.queued {
				online.line_gather_action(match.line, .Leave_Queue)
			} else {
				online.line_gather_action(match.line, .Join_Queue)
			}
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
	case .Playing, .Between, .Results:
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
	case .Results:
		gather_draw_results(match, u, view_w)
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
		line = "Queue is open. Six signed-in players start a gather."
	} else {
		line = fmt.tprintf("%d/6 players are waiting for a gather.", state.queue_count)
	}
	ui.write(u, ui.BODY, line, {x + 14, y + 29}, ui.TEXT)
	xb, yb, wb, hb := gather_queue_button_rect(view_w)
	gather_button_style(u, xb, yb, wb, hb, "LEAVE QUEUE" if state.queued else "JOIN QUEUE", !state.queued, false, true)

	// The waiting-room deathmatch, below the queue: the count and map, and its toggle.
	ui.rule(u, x + 14, x + w - 14, y + 46, ui.LINE)
	xd, yd, wd, hd := gather_queue_dm_button_rect(view_w)
	dm_text := gather_dm_status(&state)
	ui.write(u, ui.BODY, dm_text, {x + 14, yd + (hd - ui.height_of(u, ui.BODY)) / 2}, ui.ACCENT if state.dm_joined else ui.TEXT)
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

@(private = "file")
gather_draw_results :: proc(match: ^Match, u: ^ui.Ui, view_w: f32) {
	state := match.line.gather
	x, y, w, h := gather_results_rect(view_w)
	gather_panel_box(u, x, y, w, h)
	gather_text_mid(u, ui.SECTION, fmt.tprintf("GATHER #%d COMPLETE", state.match_id), view_w / 2, y + 12, ui.ACCENT)
	title: string
	switch state.my_team {
	case .Alpha, .Bravo:
		title = "YOUR TEAM WON" if (state.alpha_wins > state.bravo_wins && state.my_team == .Alpha) || (state.bravo_wins > state.alpha_wins && state.my_team == .Bravo) else "YOUR TEAM LOST" if state.alpha_wins != state.bravo_wins else "DRAW"
	case .Draw, .None:
		title = "ALPHA WON" if state.alpha_wins > state.bravo_wins else "BRAVO WON" if state.bravo_wins > state.alpha_wins else "DRAW"
	}
	gather_text_mid(u, ui.BOLD, title, view_w / 2, y + 34, ui.TEXT)
	gather_text_mid(u, ui.BOLD, fmt.tprintf("ALPHA %d  -  %d BRAVO", state.alpha_wins, state.bravo_wins), view_w / 2, y + 58, ui.TEXT)
	names: [3]string
	count := 0
	for i in 0 ..< 3 {
		if state.map_names[i].length > 0 {
			names[count] = gather_map_title(utils.short_string_text(&state.map_names[i]))
			count += 1
		}
	}
	gather_text_mid(u, ui.BODY, strings.join(names[:count], "  ·  "), view_w / 2, y + 84, ui.MUTED)
	gather_text_mid(u, ui.TINY, fmt.tprintf("Queue reopens in %d seconds.", state.vote_seconds), view_w / 2, y + 104, ui.FAINT)
}
