package match

import sa "core:container/small_array"
import "core:fmt"
import "core:math"
import "core:strings"

import rl "vendor:raylib"

import sim "../../../core/game"
import net "../../../core/network"
import res "../../../core/resources"
import "../../../core/utils"
import "../draw"
import "../hud"
import "../input"
import "../online"
import "../sound"
import "../ui"

// The Super Soldat Mates (SSM), the dedicated Super Soldat Mates server's up-to-six
// movement minigame, on the client:
//
//   - The map fills the screen: match_draw renders the chosen real Soldat map (one of
//     four Smash-style fight maps, picked by the server) through the ordinary world
//     renderer, framed around both fighters by ssm_view.odin with a distance-based
//     auto-zoom and gosteks drawn at 3x size.
//   - The only in-fight UI is each fighter's name and remaining life as a percentage,
//     in the top corners (and the mouse pointer for mouse aim). No bars, clocks, round
//     banners, queue strip, help panel, chat or result boxes clutter the map.
//   - Lobby controls (PRACTICE / JOIN CHALLENGER QUEUE / LEAVE SUPER SOLDAT MATES) appear as
//     small buttons in the corner only while the player is not in a live fight; they
//     are hidden during Countdown/Fighting/Round_End and in offline training. The
//     Escape menu still works over the fight.
//   - Movement-only: no powers, specials, attacks, projectiles, weapons, kits or
//     pickups. Input goes to the fighter from the SSM section of Keybinds, plus mouse
//     aim. The server steps two unarmed core soldiers on the map's polygons.

SSM_MARGIN :: f32(18)
SSM_AIM_DEADZONE :: f32(6) // cursor units either side of the fighter that leave auto-facing

SSM_PERCENT_STYLE :: ui.Style{.Bold, 26, 0.02}
SSM_MULTI_STYLE :: ui.Style{.Bold, 30, 0.06}
SSM_NAME_STYLE :: ui.Style{.Bold, 12.5, 0.03}
SSM_WEAPON_STYLE :: ui.Style{.Bold, 9.5, 0.02}
SSM_POINT_STYLE :: ui.Style{.Bold, 10.5, 0.03}
SSM_TIMER_STYLE :: ui.Style{.Bold, 22, 0.04}
SSM_BUTTON_STYLE :: ui.Style{.Bold, 10.5, 0.02}

SSM_SHADOW :: rl.Color{0, 0, 0, 190}
SSM_TEXT :: rl.Color{255, 255, 255, 255}
SSM_TEXT_LOW :: rl.Color{255, 128, 128, 255}
SSM_BUTTON_BG :: rl.Color{14, 8, 28, 205}
SSM_BUTTON_BORDER :: rl.Color{255, 255, 255, 140}
SSM_BUTTON_HOT :: rl.Color{46, 28, 78, 230}
SSM_BUTTON_OFF :: rl.Color{170, 164, 190, 110}

Ssm_Box :: struct {
	x, y, w, h: f32,
}

// Whether the offline training screen is running on this machine.
ssm_offline_active :: proc(match: ^Match) -> bool {
	return match.mode == .Offline && match.ssm_offline.active
}

// Whether the Super Soldat Mates screen owns this player's match. Offline training always does.
// Online, a participant or queued player sees it; otherwise a running deathmatch (or a
// deathmatch place) keeps that player on the deathmatch screen, and the two mini-games
// can run side by side. A player in neither sees it while the deathmatch is idle.
ssm_overlay_visible :: proc(ssm: ^net.Msg_SSM_State, ssm_known: bool, gather: ^net.Msg_Gather_State, gather_known: bool, dm_active: bool, me: u8) -> bool {
	if !ssm_known || !ssm.active do return false
	if role, _ := online.ssm_role_of(ssm, me); role != .None do return true
	if gather_known && gather.phase == .Idle {
		if gather.dm_joined || dm_active do return false
	}
	return true
}

ssm_overlay_active :: proc(match: ^Match) -> bool {
	if ssm_offline_active(match) do return true
	if match.mode != .Online || match.line == nil do return false
	n := match.line
	return ssm_overlay_visible(&n.ssm, n.ssm_known, &n.gather, n.gather_known, gather_dm_active(match), u8(match.me))
}

// The state and frame the screen reads: the line's online, or the offline simulator's.
ssm_state_ptr :: proc(match: ^Match) -> ^net.Msg_SSM_State {
	if ssm_offline_active(match) do return &match.ssm_offline.state
	if match.line != nil && match.line.ssm_known && match.line.ssm.active do return &match.line.ssm
	return nil
}

ssm_frame_view :: proc(match: ^Match) -> (frame: net.Msg_SSM_Frame, timer: u16) {
	if ssm_offline_active(match) {
		frame = match.ssm_offline.frame
		timer = frame.timer_ticks
		return
	}
	if match.line == nil do return
	return ssm_view_frame(match)
}

// The frame to draw: the last one the server sent, or a stand-in built from the state
// for the tick before the first frame arrives.
ssm_view_frame :: proc(match: ^Match) -> (frame: net.Msg_SSM_Frame, timer: u16) {
	n := match.line
	state := &n.ssm
	timer = ssm_phase_timer(state.phase)
	if n.ssm_frame_known && state.phase != .Waiting {
		frame = n.ssm_frame
		if frame.phase == state.phase do timer = frame.timer_ticks
		frame.phase = state.phase
		frame.round = state.round
		return
	}
	v := &match.ssm_view
	spawn0, spawn1 := sim.FIGHT_MAPS[0].spawns[0], sim.FIGHT_MAPS[0].spawns[1]
	if v.loaded {
		spawn0, spawn1 = v.spawns[0], v.spawns[1]
	}
	frame.phase = state.phase
	frame.round = state.round
	frame.fighters[0] = {
		active = true, slot = state.champion.slot, lives = 3, character = state.champion.fighter, x = spawn0.x, y = spawn0.y,
		facing_left = false, health = 100, state = .Idle,
	}
	if state.roster_count > 1 {
		for i in 0 ..< min(int(state.roster_count), net.SSM_MAX_FIGHTERS) {
			f := state.roster[i]
			frame.fighters[i] = {
				active = true, slot = f.slot, lives = 3, character = f.fighter,
				x = v.spawns[i].x if v.loaded else spawn1.x, y = v.spawns[i].y if v.loaded else spawn1.y,
				facing_left = i % 2 == 1, health = 100, state = .Idle,
			}
		}
	} else if state.challenger.slot != net.SSM_NO_SLOT {
		frame.fighters[1] = {
			active = true, slot = state.challenger.slot, lives = 3, character = state.challenger.fighter, x = spawn1.x, y = spawn1.y,
			facing_left = true, health = 100, state = .Idle,
		}
	}
	if state.practice {
		frame.fighters[1].active = true
		frame.fighters[1].slot = net.SSM_NO_SLOT
		frame.fighters[1].character = .Ryu
	}
	return
}

ssm_phase_timer :: proc(phase: net.SSM_Phase) -> u16 {
	switch phase {
	case .Countdown: return online.SSM_COUNTDOWN_TICKS
	case .Fighting:  return online.SSM_ROUND_TICKS
	case .Round_End: return online.SSM_ROUND_END_TICKS
	case .Match_End: return online.SSM_MATCH_END_TICKS
	case .Inactive, .Waiting:
	}
	return 0
}

// ---------------------------------------------------------------------------------
// Actions

ssm_join :: proc(match: ^Match) {
	if match.line != nil do online.line_ssm_action(match.line, .Join)
}

ssm_leave :: proc(match: ^Match) {
	if ssm_offline_active(match) {
		match.request = Leave{}
		return
	}
	if match.line != nil do online.line_ssm_action(match.line, .Leave)
}

ssm_practice_toggle :: proc(match: ^Match) {
	if ssm_offline_active(match) do return
	if match.line != nil do online.line_ssm_action(match.line, .Practice)
}

// ---------------------------------------------------------------------------------
// Input

// The mouse aim vector from my fighter toward the cursor, in world space. Zero when
// there is no mouse aim to send (the server then aims at the nearest opponent).
ssm_aim :: proc(match: ^Match) -> (ax, ay: f32) {
	if hud.menus_any_open(&match.hud.menus) do return
	state := ssm_state_ptr(match)
	if state == nil do return
	v := &match.ssm_view
	if !v.loaded do return
	frame, _ := ssm_frame_view(match)
	ff: ^net.SSM_Fighter_Frame
	for i in 0 ..< net.SSM_MAX_FIGHTERS {
		f := &frame.fighters[i]
		if !f.active do continue
		if ssm_offline_active(match) && i == 0 {
			ff = f
			break
		}
		if f.slot == u8(match.me) {
			ff = f
			break
		}
	}
	if ff == nil do return
	cursor_world := draw.camera_to_world(v.camera, {match.input.cursor.x, match.input.cursor.y})
	dx, dy := cursor_world.x - ff.x, cursor_world.y - ff.y
	d := f32(dx * dx + dy * dy)
	if d < 0.0001 do return
	mag := f32(math.sqrt(f32(d)))
	return dx / mag, dy / mag
}

// Movement keys held this tick from the SSM section of Keybinds, plus fire/heavy and
// the world aim vector from the mouse.
ssm_read_keys :: proc(match: ^Match) -> (dir, buttons, extra: u8, aim_x, aim_y: f32) {
	binds := match.config.ssm_binds
	game := match.config.binds
	aim_x, aim_y = ssm_aim(match)
	down :: proc(b, g: map[string]string, soldat, fight: string) -> bool {
		return input.bound_down(g, soldat) || input.bound_down(b, fight)
	}
	fire := input.bound_down(game, "+fire") || input.bound_down(binds, "+ssm_light") || input.bound_down(binds, "+ssm_secondary")
	heavy := input.bound_down(game, "+drop") || input.bound_down(binds, "+ssm_heavy")
	change := input.bound_down(game, "+change")
	reload := input.bound_down(game, "+reload")
	shield := input.bound_down(binds, "+ssm_block")
	return online.ssm_input_bits(
		down(binds, game, "+left", "+ssm_left"),
		down(binds, game, "+right", "+ssm_right"),
		down(binds, game, "+jump", "+ssm_jump"),
		down(binds, game, "+crouch", "+ssm_crouch"),
		down(binds, game, "+jet", "+ssm_jet"),
		down(binds, game, "+prone", "+ssm_prone"),
		fire,
		heavy,
		change,
		reload,
		shield,
		aim_x,
		aim_y,
	)
}

// Each tick: while a match is being fought and I am one of its two fighters, send the
// held movement input. Neutral while the Escape menu or settings are up.
ssm_tick :: proc(match: ^Match) {
	n := match.line
	if match.mode != .Online || n == nil || !online.line_live(n) do return
	if !n.ssm_known || !n.ssm.active do return
	#partial switch n.ssm.phase {
	case .Countdown, .Fighting:
	case .Inactive, .Waiting, .Round_End, .Match_End:
		return
	}
	slot := u8(match.me)
	participant := slot == n.ssm.champion.slot || slot == n.ssm.challenger.slot
	for i in 0 ..< min(int(n.ssm.roster_count), net.SSM_MAX_FIGHTERS) {
		if n.ssm.roster[i].slot == slot do participant = true
	}
	if !participant do return
	dir, buttons, extra: u8
	aim_x, aim_y: f32
	if !match.in_settings && .Escape not_in match.hud.menus.open && !match.input.clicked {
		dir, buttons, extra, aim_x, aim_y = ssm_read_keys(match)
	}
	online.line_ssm_input(n, dir, buttons, extra, aim_x, aim_y)
}

// Keys while the Super Soldat Mates owns the screen: the Escape menu, its keys, and nothing
// else. There is no chat prompt over the clean map; the mouse still moves the pointer
// for the lobby buttons and the Escape menu.
ssm_keys :: proc(match: ^Match, config: ^res.Client_Config, sounds: ^sound.Sound) {
	if match.radio.open do match.radio = {cooldown = match.radio.cooldown}
	menus := &match.hud.menus
	if .Weapons in menus.open do hud.menus_show(menus, .Weapons, false)
	if .Team in menus.open do hud.menus_show(menus, .Team, false)
	if .Kick in menus.open do hud.menus_show(menus, .Kick, false)
	if .Map in menus.open do hud.menus_show(menus, .Map, false)
	menu := hud.menus_any_open(menus)
	actions := input.input_poll(&match.input, config, match.camera.view, menu, 0, false, false)
	menus_follow(match)
	if !menu {
		for action in sa.slice(&actions) {
			rest := action
			for rest != "" {
				part, _, after := strings.partition(rest, ";")
				if strings.trim_space(part) == "escmenu" do command_run(match, "escmenu")
				rest = after
			}
		}
	}
	if menu {
		taken := input.input_menu_keys(&match.input)
		if menu_keys(match, config, sounds, taken) {
			match.request = Leave{}
			return
		}
	}
}

// ---------------------------------------------------------------------------------
// Lobby controls (shown only while not in a live fight of my own)

SSM_Layout :: struct {
	w, h:          f32,
	join:          Ssm_Box,
	leave:         Ssm_Box,
	join_caption:  string, // JOIN CHALLENGER QUEUE, PRACTICE or STOP PRACTICE
	join_enabled:  bool,
	join_practice: bool,
	leave_enabled: bool,
	buttons_shown: bool,
	offline:       bool,
}

ssm_overlay_layout :: proc(match: ^Match, view_w: f32) -> (l: SSM_Layout) {
	state := ssm_state_ptr(match)
	if state == nil do return
	l.w, l.h = view_w, ui.VIEW_HEIGHT
	l.offline = ssm_offline_active(match)
	if l.offline do return // offline training is a clean map; Escape leaves it

	slot := u8(match.me)
	signed_in := match.line.hello.token.length > 0
	actions_open := !match.line.gather_known || match.line.gather.phase == .Idle
	role, _ := online.ssm_role_of(state, slot)
	can_join, _ := online.ssm_can_join(state, true, slot, signed_in)
	can_leave, _ := online.ssm_can_leave(state, true, slot)

	// During a live round of my own (not waiting, not a continuous practice) the map
	// stays clean: no lobby buttons, only the two name/life labels.
	live := state.phase == .Countdown || state.phase == .Fighting || state.phase == .Round_End
	l.buttons_shown = !(live && role != .None && !state.practice)
	if !l.buttons_shown do return

	leave_caption :: "LEAVE SUPER SOLDAT MATES"
	leave_w := f32(68) + f32(len(leave_caption)) * 6.1
	l.leave = {view_w - SSM_MARGIN - leave_w, SSM_MARGIN, leave_w, 24}
	l.join_caption = "JOIN CHALLENGER QUEUE"
	l.join_practice = false
	l.join_enabled = actions_open && can_join
	l.leave_enabled = actions_open && can_leave
	if state.practice {
		if role == .Champion {
			l.join_caption, l.join_practice, l.join_enabled = "STOP PRACTICE", true, actions_open
		}
	} else if role == .Champion && state.phase == .Waiting {
		l.join_caption, l.join_practice, l.join_enabled = "PRACTICE", true, actions_open
	}
	if role == .None || role == .Champion || role == .Challenger || role == .Fighter || role == .Queued {
		join_w := f32(68) + f32(len(l.join_caption)) * 6.1
		l.join = {l.leave.x - 8 - join_w, l.leave.y, join_w, l.leave.h}
	}
	return
}

@(private = "file")
ssm_inside :: proc(point: [2]f32, x, y, w, h: f32) -> bool {
	return point.x >= x && point.x < x + w && point.y >= y && point.y < y + h
}

// The Soldat crosshair belongs to a live fight of my own, including practice against the
// Training Dummy (whose STOP PRACTICE button stays clickable while the crosshair is drawn).
// The pointer is for the waiting room and for spectating someone else's live round.
ssm_crosshair_shown :: proc(state: ^net.Msg_SSM_State, slot: u8) -> bool {
	if state == nil do return false
	role, _ := online.ssm_role_of(state, slot)
	#partial switch role {
	case .Champion, .Challenger, .Fighter:
	case .None, .Queued:
		return false
	}
	return state.phase == .Countdown || state.phase == .Fighting || state.phase == .Round_End
}

ssm_panel_input :: proc(match: ^Match) {
	if !ssm_overlay_active(match) do return
	if match.settings || hud.menus_any_open(&match.hud.menus) do return
	if !rl.IsMouseButtonPressed(.LEFT) || match.input.clicked do return
	point := match.input.cursor
	l := ssm_overlay_layout(match, match.camera.view.x)
	if !l.buttons_shown do return
	if l.join_enabled && l.join.w > 0 && ssm_inside(point, l.join.x, l.join.y, l.join.w, l.join.h) {
		match.input.clicked = true
		if l.join_practice {
			ssm_practice_toggle(match)
		} else {
			ssm_join(match)
		}
		return
	}
	if l.leave_enabled && ssm_inside(point, l.leave.x, l.leave.y, l.leave.w, l.leave.h) {
		match.input.clicked = true
		ssm_leave(match)
		return
	}
}

// ---------------------------------------------------------------------------------
// Drawing: names and life percentages, the optional lobby buttons, the pointer

ssm_player_look :: proc(match: ^Match) -> sim.Look {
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

ssm_side_name :: proc(state: ^net.Msg_SSM_State, f: ^net.SSM_Fighter_Frame) -> string {
	if state.roster_count > 0 {
		for i in 0 ..< min(int(state.roster_count), net.SSM_MAX_FIGHTERS) {
			if state.roster[i].slot == f.slot && f.slot != net.SSM_NO_SLOT {
				name := utils.short_string_text(&state.roster[i].name)
				return name if name != "" else "Fighter"
			}
		}
	}
	if state.champion.slot != net.SSM_NO_SLOT && f.slot == state.champion.slot {
		name := utils.short_string_text(&state.champion.name)
		return name if name != "" else "Champion"
	}
	if state.practice do return "Practice Dummy"
	if state.challenger.slot != net.SSM_NO_SLOT && f.slot == state.challenger.slot {
		name := utils.short_string_text(&state.challenger.name)
		return name if name != "" else "Challenger"
	}
	return ""
}

@(private = "file")
ssm_fit :: proc(u: ^ui.Ui, style: ui.Style, text: string, width: f32) -> string {
	if width <= 0 do return ""
	if ui.width_of(u, style, text) <= width do return text
	for n := len(text); n > 0; n -= 1 {
		cut := strings.concatenate({text[:n], "..."}, context.temp_allocator)
		if ui.width_of(u, style, cut) <= width do return cut
	}
	return "..."
}

@(private = "file")
ssm_text_shadow :: proc(u: ^ui.Ui, style: ui.Style, text: string, at: [2]f32, color: rl.Color, right := false) {
	x := at.x - ui.width_of(u, style, text) if right else at.x
	ui.write(u, style, text, {x + 1.6, at.y + 1.8}, SSM_SHADOW)
	ui.write(u, style, text, {x, at.y}, color)
}

@(private = "file")
ssm_text_center_shadow :: proc(u: ^ui.Ui, style: ui.Style, text: string, at: [2]f32, color: rl.Color) {
	x := at.x - ui.width_of(u, style, text) / 2
	ui.write(u, style, text, {x + 1.6, at.y + 1.8}, SSM_SHADOW)
	ui.write(u, style, text, {x, at.y}, color)
}

@(private = "file")
ssm_button :: proc(u: ^ui.Ui, b: Ssm_Box, label: string, hovered, enabled: bool) {
	bg := SSM_BUTTON_HOT if hovered else SSM_BUTTON_BG
	border := SSM_BUTTON_BORDER if enabled else {255, 255, 255, 50}
	ui.box_r(u, b.x, b.y, b.w, b.h, 6, bg, border)
	text := SSM_TEXT if enabled else SSM_BUTTON_OFF
	ui.write(u, SSM_BUTTON_STYLE, label, {b.x + (b.w - ui.width_of(u, SSM_BUTTON_STYLE, label)) / 2, b.y + (b.h - ui.height_of(u, SSM_BUTTON_STYLE)) / 2}, text)
}

// The full-screen Super Soldat Mates screen: the real map fills the window; the only fight UI
// is each fighter's name and remaining life percentage in the top corners.
ssm_draw :: proc(match: ^Match, u: ^ui.Ui, config: ^res.Client_Config, data: ^hud.Hud_Data) {
	state := ssm_state_ptr(match)
	if state == nil do return
	frame, _ := ssm_frame_view(match)
	view_w := u.width
	l := ssm_overlay_layout(match, view_w)
	offline := ssm_offline_active(match)

	// Names, points, weapons and life percentages along the bottom of the map, one
	// column per active fighter (up to six). Predator hides an opponent's body, not the
	// profile column.
	active: [net.SSM_MAX_FIGHTERS]int
	active_count := 0
	for i in 0 ..< net.SSM_MAX_FIGHTERS {
		f := &frame.fighters[i]
		if !f.active do continue
		if ssm_side_name(state, f) == "" do continue
		active[active_count] = i
		active_count += 1
	}
	if active_count > 0 {
		col_w := view_w / f32(active_count)
		max_w := col_w - 16
		for k in 0 ..< active_count {
			f := &frame.fighters[active[k]]
			shown_name := fmt.tprintf("%s  x%d", ssm_side_name(state, f), f.lives)
			name := ssm_fit(u, SSM_NAME_STYLE, shown_name, max_w)
			pct := clamp(int(f.health), 0, 100)
			label := fmt.tprintf("%d%%", pct)
			col := SSM_TEXT_LOW if pct <= 25 else SSM_TEXT
			cx := col_w * (f32(k) + 0.5)
			weapon_text := "FISTS"
			if f.weapon != .Punch {
				weapon_name := data.weapon_names[f.weapon]
				if weapon_name == "" do weapon_name = "WEAPON"
				weapon_text = fmt.tprintf("%s  %d", weapon_name, f.ammo)
			}
			name_y := f32(ui.VIEW_HEIGHT - 50)
			points_text := fmt.tprintf("%d PTS", f.points)
			ssm_text_center_shadow(u, SSM_POINT_STYLE, points_text, {cx, name_y - 28}, SSM_TEXT)
			ssm_text_center_shadow(u, SSM_WEAPON_STYLE, ssm_fit(u, SSM_WEAPON_STYLE, weapon_text, max_w), {cx, name_y - 14}, SSM_TEXT)
			ssm_text_center_shadow(u, SSM_NAME_STYLE, name, {cx, name_y}, SSM_TEXT)
			ssm_text_center_shadow(u, SSM_PERCENT_STYLE, label, {cx, name_y + 16}, col)
		}
	}

	// The round timer along the top, counting down from 1:30 (or the ready-up seconds).
	if frame.phase == .Countdown || frame.phase == .Fighting || frame.phase == .Round_End {
		secs := (int(frame.timer_ticks) + sim.TICK_RATE - 1) / sim.TICK_RATE
		label := fmt.tprintf("%d:%02d", secs / 60, secs % 60)
		ssm_text_center_shadow(u, SSM_TIMER_STYLE, label, {view_w / 2, 10}, SSM_TEXT)
	}

	// The local player's kill messages: "You killed X", "Killed by X", and the
	// double/triple/multi-kill callouts, in the normal Soldat feed's big-message style.
	if now := rl.GetTime(); now < match.ssm_view.msg_until && match.ssm_view.msg_kind != .None {
		text := ""
		col := rl.Color{255, 220, 80, 255}
		other_name := "Player"
		if int(match.ssm_view.msg_other) < net.SSM_MAX_FIGHTERS {
			other_name = ssm_side_name(state, &frame.fighters[int(match.ssm_view.msg_other)])
			if other_name == "" do other_name = "Player"
		}
		switch match.ssm_view.msg_kind {
		case .Killed_Foe:  text, col = fmt.tprintf("You killed %s", other_name), {234, 53, 48, 255}
		case .Killed_By:   text, col = fmt.tprintf("Killed by %s", other_name), {197, 48, 37, 255}
		case .Double_Kill: text, col = "DOUBLE KILL", {255, 220, 80, 255}
		case .Triple_Kill: text, col = "TRIPLE KILL", {255, 150, 60, 255}
		case .Multi_Kill:  text, col = "MULTI KILL", {255, 80, 80, 255}
		case .None:
		}
		if text != "" {
			fade := clamp(f32((match.ssm_view.msg_until - now) / 0.35), 0.0, 1.0)
			col.a = u8(f32(255) * fade)
			ssm_text_center_shadow(u, SSM_MULTI_STYLE, text, {view_w / 2, ui.VIEW_HEIGHT * 0.16}, col)
		}
	}

	// The 0.5s shield: the electric_ring spark sheet around every shielded fighter.
	if match.ssm_art_loaded && match.ssm_view.loaded {
		ring_frame := int(rl.GetTime() * 60) % 30
		for f, side in frame.fighters {
			if !f.active || !f.shield || f.health <= 0 do continue
			local := (offline && side == 0) || (!offline && f.slot != net.SSM_NO_SLOT && f.slot == u8(match.me))
			if (f.kits & net.SSM_KIT_PREDATOR) != 0 && !local do continue
			sol := &match.ssm_view.game.world.soldiers[sim.Soldier_Id(side)]
			joints := sim.soldier_pose(match.ssm_view.game.resources.animations, sol, sol.body.pos)
			center := (joints[9] + joints[10]) * 0.5
			sx, sy := ssm_view_world_to_ui(match, center)
			if sx < -80 || sx > view_w + 80 || sy < -80 || sy > ui.VIEW_HEIGHT + 80 do continue
			size := (125.0 / 1.5) * 0.25 * match.ssm_view.camera.zoom * u.scale
			draw.ssm_draw_fx_px(&match.ssm_art, .Electric_Ring, ring_frame, {sx * u.scale, sy * u.scale}, size, 0, rl.WHITE)
		}
	}

	// Soldat's Berserk and Predator kit sprites at their world places.
	if match.ssm_view.loaded && match.ssm_art_loaded {
		for k, i in frame.kits {
			if !k.active do continue
			x, y := ssm_view_world_to_ui(match, {k.x, k.y})
			if x < -40 || x > view_w + 40 || y < -40 || y > ui.VIEW_HEIGHT + 40 do continue
			kit := int(k.kind) - 1
			if kit < 0 || kit > 2 do continue
			bob := math.sin(f32(rl.GetTime()) * 4 + f32(i)) * 2.0
			draw.ssm_draw_kit_px(&match.ssm_art, kit, {(x + bob * 0.3) * u.scale, (y + bob) * u.scale}, 32 * u.scale)
		}
	}

	// Lobby buttons only while not in a live round of my own.
	if l.buttons_shown {
		interactive := !hud.menus_any_open(&match.hud.menus) && !match.in_settings
		point := match.input.cursor
		join_hot := interactive && l.join_enabled && l.join.w > 0 && ssm_inside(point, l.join.x, l.join.y, l.join.w, l.join.h)
		leave_hot := interactive && l.leave_enabled && ssm_inside(point, l.leave.x, l.leave.y, l.leave.w, l.leave.h)
		if l.join.w > 0 do ssm_button(u, l.join, l.join_caption, join_hot, l.join_enabled)
		ssm_button(u, l.leave, "LEAVE SUPER SOLDAT MATES", leave_hot, l.leave_enabled)
	}

	// The mouse aim is shown with Soldat's normal aim crosshair during a live fight,
	// like the core game. The lobby buttons are menus and keep the pointer; an open
	// overlay menu draws its own pointer above this.
	if !match.in_settings && !hud.menus_any_open(&match.hud.menus) {
		if l.buttons_shown && !ssm_crosshair_shown(state, u8(match.me)) {
			graphics := &config.graphics
			hud.pointer_draw(u, &match.hud.art, match.input.cursor, rl.Color(graphics.cursor_color), f32(clamp(graphics.cursor_size, 50, 200)) / 100)
		} else {
			aim := data^
			aim.cursor = match.input.cursor
			aim.under_cursor = ""
			aim.friend = false
			aim.mine.inaccuracy = 0
			hud.draw_crosshair(u, &match.hud.art, &aim)
		}
		rl.EndBlendMode() // the picture is premultiplied; the shapes are not
	}
}
