package match

import sa "core:container/small_array"
import "core:fmt"
import "core:math"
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
import "../sound"
import "../ui"

// SSF3, the gather waiting room's 1v1 fighting minigame, on the client:
//
//   - The full-screen fighting overlay, drawn instead of the HUD and the gather panel
//     while the server says SSF3 is active: the two fighters' gosteks on a stage (from
//     Msg_SSF3_Frame's positions), health bars, round wins, names, fighter names, round
//     timer and countdown, combo counter, projectiles, hit/block flashes, round and match
//     results with MMR, the challenger queue, and the fighter picker and JOIN CHALLENGER
//     QUEUE / LEAVE SSF3 buttons.
//   - While SSF3 is active the ordinary Soldat gameplay input is gated: keys go to the
//     fight (A/D move, W jump, S crouch, J light, K heavy, L block; sent every tick as
//     Msg_SSF3_Input to the server, never positions), and nothing shoots, votes or opens
//     chat. The Escape menu and voice push-to-talk keep working (voice is read from its
//     own key by voice_tick, which still runs; the Escape/leave/settings menu stays).
//   - The SSF3 block above the deathmatch in the idle queue panel, and the same
//     picker/join used on the Gather page, come from online/ssf3.odin's helpers.

SSF3_MARGIN :: f32(24)
SSF3_GROUND_Y :: f32(318)
SSF3_FIGHTER_SCALE :: f32(3.05) // gostek ~26 world units tall -> ~79 units on the stage
SSF3_CHIP_H :: f32(46)
SSF3_CHIP_GAP :: f32(8)
SSF3_NOTE_MAX :: 66

// The overlay's own lettering, on top of the ui's styles.
SSF3_TITLE :: ui.Style{.Display, 17, 0.03}
SSF3_TIMER :: ui.Style{.Bold, 24, 0.02}
SSF3_BIG :: ui.Style{.Bold, 36, 0.04}
SSF3_NAME :: ui.Style{.Bold, 13, 0.01}
SSF3_CHIP_NAME :: ui.Style{.Bold, 11.5, 0.01}

SSF3_BG_TOP :: rl.Color{26, 21, 40, 255}
SSF3_BG_BOTTOM :: rl.Color{8, 9, 15, 255}
SSF3_ARENA_BACK :: rl.Color{16, 14, 26, 150}
SSF3_FLOOR_TOP :: rl.Color{17, 15, 26, 255}
SSF3_FLOOR_BOTTOM :: rl.Color{8, 9, 15, 255}
SSF3_HP_BG :: rl.Color{24, 18, 28, 255}
SSF3_HP_GOOD :: rl.Color{104, 214, 132, 255}
SSF3_HP_WARN :: rl.Color{236, 192, 84, 255}
SSF3_HP_LOW :: rl.Color{232, 85, 74, 255}
SSF3_PIP_ON :: rl.Color{246, 208, 96, 255}
SSF3_PIP_OFF :: rl.Color{46, 42, 58, 255}

// A box in the overlay's layout (view units).
Ssf3_Box :: struct {
	x, y, w, h: f32,
}

// Whether the SSF3 screen owns the match: the server says SSF3 is running. The server
// only runs it in the gather's idle waiting room, and cancels it when a gather starts.
ssf3_overlay_active :: proc(match: ^Match) -> bool {
	return match.mode == .Online && match.line != nil && match.line.ssf3_known && match.line.ssf3.active
}

// ---------------------------------------------------------------------------------
// Actions

// The player picked a fighter: always remembered for the next join; a participant who
// is allowed to change now (queue member, waiting champion, champion in Match_End) also
// tells the server with .Select_Fighter.
ssf3_pick_fighter :: proc(match: ^Match, fighter: net.SSF3_Fighter) {
	online.ssf3_fighter_set(fighter)
	n := match.line
	if n == nil || !n.ssf3_known || !n.ssf3.active do return
	slot := u8(match.me)
	role, _ := online.ssf3_role_of(&n.ssf3, slot)
	if role == .None do return
	if !online.ssf3_can_select(&n.ssf3, true, slot) do return
	online.line_ssf3_action(n, .Select_Fighter, fighter)
}

// Join SSF3 with `fighter` (the first in becomes waiting champion; the second starts a
// match; later joiners enter the challenger queue, the server decides which).
ssf3_join :: proc(match: ^Match, fighter: net.SSF3_Fighter) {
	online.ssf3_fighter_set(fighter)
	if match.line != nil do online.line_ssf3_action(match.line, .Join, fighter)
}

// Leave SSF3: the queue, or the champion spot, or a live match (a forfeit).
ssf3_leave :: proc(match: ^Match) {
	if match.line != nil do online.line_ssf3_action(match.line, .Leave, online.ssf3_fighter_pick())
}

// ---------------------------------------------------------------------------------
// Input

// The fighting keys held this tick: A/D/W/S move, jump, crouch; J light, K heavy, L
// block. Arrow keys work as movement too, for players who use them in Soldat.
ssf3_read_keys :: proc() -> (dir, buttons: u8) {
	left := rl.IsKeyDown(.A) || rl.IsKeyDown(.LEFT)
	right := rl.IsKeyDown(.D) || rl.IsKeyDown(.RIGHT)
	up := rl.IsKeyDown(.W) || rl.IsKeyDown(.UP)
	down := rl.IsKeyDown(.S) || rl.IsKeyDown(.DOWN)
	light := rl.IsKeyDown(.J)
	heavy := rl.IsKeyDown(.K)
	block := rl.IsKeyDown(.L)
	return online.ssf3_input_bits(left, right, up, down, light, heavy, block)
}

// Each tick: while a match is being fought and I am one of its two fighters, send the
// held fighting input to the server. Nothing when I am a spectator, the waiting champion
// or queued, and nothing outside the two fighters' phases. While the Escape menu or the
// settings are up a neutral input is sent, so the fighter stands rather than keeps the
// keys held when the menu opened.
ssf3_tick :: proc(match: ^Match) {
	n := match.line
	if match.mode != .Online || n == nil || !online.line_live(n) do return
	if !n.ssf3_known || !n.ssf3.active do return
	#partial switch n.ssf3.phase {
	case .Countdown, .Fighting:
	case .Inactive, .Waiting, .Round_End, .Match_End:
		return
	}
	slot := u8(match.me)
	if slot != n.ssf3.champion.slot && slot != n.ssf3.challenger.slot do return
	dir, buttons: u8
	if !match.in_settings && .Escape not_in match.hud.menus.open {
		dir, buttons = ssf3_read_keys()
	}
	online.line_ssf3_input(n, dir, buttons)
}

// The keys read while SSF3 owns the screen: only the Escape menu's own key and the open
// menu's keys. Nothing shoots, moves, votes or opens chat; the mouse still moves the
// cursor for the overlay's buttons and the Escape menu. Voice push-to-talk is read from
// its key by voice_tick, which is untouched.
ssf3_keys :: proc(match: ^Match, config: ^res.Client_Config, sounds: ^sound.Sound) {
	if prompt_up(match) do prompt_close(match)
	if match.radio.open do match.radio = {cooldown = match.radio.cooldown}
	menus := &match.hud.menus
	if .Weapons in menus.open do hud.menus_show(menus, .Weapons, false)
	if .Team in menus.open do hud.menus_show(menus, .Team, false)
	if .Kick in menus.open do hud.menus_show(menus, .Kick, false)
	if .Map in menus.open do hud.menus_show(menus, .Map, false)
	menu := hud.menus_any_open(menus)
	actions := input.input_poll(&match.input, config, match.camera.view, menu, 0, false, false)
	menus_follow(match)
	for action in sa.slice(&actions) {
		rest := action
		for rest != "" {
			part, _, after := strings.partition(rest, ";")
			if strings.trim_space(part) == "escmenu" do command_run(match, "escmenu")
			rest = after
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
// The overlay's geometry, shared by drawing and the clicks

SSF3_Layout :: struct {
	w, h:            f32,
	cx:              f32,
	stage_x0:        f32,
	stage_x1:        f32,
	ground_y:        f32,
	k:               f32, // stage x (0..1000) -> view x
	y_scale:         f32, // stage y (height above the ground) -> view y
	fig_scale:       f32, // world units -> view units for the gostek preview
	fig_h:           f32,
	chips:           [net.SSF3_FIGHTER_COUNT]Ssf3_Box,
	join:            Ssf3_Box,
	leave:           Ssf3_Box,
	join_enabled:    bool,
	leave_enabled:   bool,
	picker_enabled:  bool,
	selected:        net.SSF3_Fighter,
	role:            online.SSF3_Role,
	queue_index:     int,
	signed_in:       bool,
	actions_open:    bool,
	role_note:       string,
	note:            string,
	note_warn:       bool,
}

ssf3_overlay_layout :: proc(match: ^Match, view_w: f32) -> (l: SSF3_Layout) {
	n := match.line
	state := &n.ssf3
	slot := u8(match.me)
	signed_in := n.hello.token.length > 0
	actions_open := !n.gather_known || n.gather.phase == .Idle
	l.w, l.h = view_w, ui.VIEW_HEIGHT
	l.cx = view_w / 2
	l.stage_x0 = SSF3_MARGIN + 10
	l.stage_x1 = view_w - SSF3_MARGIN - 10
	l.ground_y = SSF3_GROUND_Y
	l.k = (l.stage_x1 - l.stage_x0) / 1000
	l.y_scale = l.k * 1.15
	l.fig_scale = SSF3_FIGHTER_SCALE
	l.fig_h = 26 * l.fig_scale
	l.signed_in = signed_in
	l.actions_open = actions_open

	inner_w := view_w - 2 * SSF3_MARGIN
	chip_w := (inner_w - SSF3_CHIP_GAP * 3) / 4
	for i in 0 ..< net.SSF3_FIGHTER_COUNT {
		l.chips[i] = {SSF3_MARGIN + f32(i) * (chip_w + SSF3_CHIP_GAP), 344, chip_w, SSF3_CHIP_H}
	}
	join_w, leave_w := f32(178), f32(116)
	l.leave = {view_w - SSF3_MARGIN - leave_w, 396, leave_w, 26}
	l.join = {l.leave.x - 8 - join_w, 396, join_w, 26}

	l.role, l.queue_index = online.ssf3_role_of(state, slot)
	l.selected = online.ssf3_selected_fighter(state, n.ssf3_known, slot)
	l.picker_enabled = online.ssf3_can_select(state, n.ssf3_known, slot)
	can_join, join_note := online.ssf3_can_join(state, n.ssf3_known, slot, signed_in)
	can_leave, _ := online.ssf3_can_leave(state, n.ssf3_known, slot)
	l.join_enabled = actions_open && can_join
	l.leave_enabled = actions_open && can_leave

	switch l.role {
	case .Champion:
		switch state.phase {
		case .Waiting:
			l.role_note = "You are the champion — waiting for a challenger. You can change fighter."
		case .Match_End:
			l.role_note = "You are the champion — change fighter or wait for the next challenger."
		case .Inactive:
			l.role_note = "You are the champion."
		case .Countdown, .Fighting, .Round_End:
			l.role_note = "You are the champion — fighter locked during the fight."
			l.note, l.note_warn = "Leaving during a fight forfeits the match — the opponent wins and MMR counts.", true
		}
	case .Challenger:
		l.role_note = "You are the challenger — fighter locked during the fight."
		l.note, l.note_warn = "Leaving during a fight forfeits the match — the opponent wins and MMR counts.", true
	case .Queued:
		l.role_note = fmt.tprintf("You are in the challenger queue (#%d) — you can change fighter.", l.queue_index + 1)
	case .None:
		if signed_in && can_join {
			l.role_note = "You're spectating — join the challenger queue to fight the champion."
		} else {
			l.role_note = "You're spectating."
			if join_note != "" {
				l.note, l.note_warn = join_note, true
			}
		}
	}
	if !actions_open {
		l.note, l.note_warn = "SSF3 closes when a gather starts.", true
	}
	return
}

// The frame to draw: the last one the server sent, or a stand-in built from the state
// for the tick before the first frame arrives. `timer` is the frame's timer, or the
// phase's full countdown/round length when the frame isn't the current phase yet.
ssf3_view_frame :: proc(n: ^online.Line) -> (frame: net.Msg_SSF3_Frame, timer: u16) {
	state := &n.ssf3
	timer = ssf3_phase_timer(state.phase)
	if n.ssf3_frame_known {
		frame = n.ssf3_frame
		if frame.phase == state.phase do timer = frame.timer_ticks
		frame.phase = state.phase
		frame.round = state.round
		return
	}
	frame.phase = state.phase
	frame.round = state.round
	frame.fighters[0] = {
		slot = state.champion.slot, character = state.champion.fighter, x = 300, y = 0,
		facing_left = false, health = 100, state = .Idle,
	}
	frame.fighters[1] = {
		slot = state.challenger.slot, character = state.challenger.fighter, x = 700, y = 0,
		facing_left = true, health = 100, state = .Idle,
	}
	return
}

ssf3_phase_timer :: proc(phase: net.SSF3_Phase) -> u16 {
	switch phase {
	case .Countdown: return online.SSF3_COUNTDOWN_TICKS
	case .Fighting:  return online.SSF3_ROUND_TICKS
	case .Round_End: return online.SSF3_ROUND_END_TICKS
	case .Match_End: return online.SSF3_MATCH_END_TICKS
	case .Inactive, .Waiting:
	}
	return 0
}

// Which side of the stage a frame's fighter is, in the state's terms: the side holding
// the champion's slot is the champion (during Match_End the winner is the champion and
// the other side is the departing challenger); the other side is the challenger.
ssf3_side_is_champion :: proc(state: ^net.Msg_SSF3_State, f: ^net.SSF3_Fighter_Frame) -> bool {
	return state.champion.slot != net.SSF3_NO_SLOT && f.slot == state.champion.slot
}

ssf3_side_name :: proc(state: ^net.Msg_SSF3_State, f: ^net.SSF3_Fighter_Frame) -> string {
	if ssf3_side_is_champion(state, f) {
		name := utils.short_string_text(&state.champion.name)
		return name if name != "" else "Champion"
	}
	if state.challenger.slot != net.SSF3_NO_SLOT && f.slot == state.challenger.slot {
		name := utils.short_string_text(&state.challenger.name)
		return name if name != "" else "Challenger"
	}
	if state.phase == .Match_End {
		name := utils.short_string_text(&state.loser_name)
		if name != "" do return name
		// A draw leaves the result fields empty: the drawn challenger is at the back of
		// the queue (or out of it when it was full); name them from there.
		count := min(int(state.queue_count), net.SSF3_QUEUE_MAX)
		for i in 0 ..< count {
			if state.queue[i].slot == f.slot {
				qname := utils.short_string_text(&state.queue[i].name)
				if qname != "" do return qname
			}
		}
		return "Challenger"
	}
	return "—"
}

ssf3_side_rounds :: proc(state: ^net.Msg_SSF3_State, f: ^net.SSF3_Fighter_Frame) -> u8 {
	return state.champion_rounds if ssf3_side_is_champion(state, f) else state.challenger_rounds
}

@(private = "file")
ssf3_inside :: proc(point: [2]f32, x, y, w, h: f32) -> bool {
	return point.x >= x && point.x < x + w && point.y >= y && point.y < y + h
}

// ---------------------------------------------------------------------------------
// Clicks on the overlay: the fighter picker and the join/leave buttons

ssf3_panel_input :: proc(match: ^Match) {
	n := match.line
	if n == nil || !ssf3_overlay_active(match) do return
	if match.settings || hud.menus_any_open(&match.hud.menus) do return
	if !rl.IsMouseButtonPressed(.LEFT) || match.input.clicked do return
	point := match.input.cursor
	l := ssf3_overlay_layout(match, match.camera.view.x)
	for i in 0 ..< net.SSF3_FIGHTER_COUNT {
		b := l.chips[i]
		if ssf3_inside(point, b.x, b.y, b.w, b.h) {
			match.input.clicked = true
			if l.picker_enabled do ssf3_pick_fighter(match, net.SSF3_Fighter(i))
			return
		}
	}
	if l.join_enabled && ssf3_inside(point, l.join.x, l.join.y, l.join.w, l.join.h) {
		match.input.clicked = true
		ssf3_join(match, l.selected)
		return
	}
	if l.leave_enabled && ssf3_inside(point, l.leave.x, l.leave.y, l.leave.w, l.leave.h) {
		match.input.clicked = true
		ssf3_leave(match)
		return
	}
}

// ---------------------------------------------------------------------------------
// Drawing: text helpers, the stage, the health bars and the controls

@(private = "file")
ssf3_fit :: proc(u: ^ui.Ui, style: ui.Style, text: string, width: f32) -> string {
	if width <= 0 do return ""
	if ui.width_of(u, style, text) <= width do return text
	for n := len(text); n > 0; n -= 1 {
		cut := strings.concatenate({text[:n], "..."}, context.temp_allocator)
		if ui.width_of(u, style, cut) <= width do return cut
	}
	return "..."
}

@(private = "file")
ssf3_text_mid :: proc(u: ^ui.Ui, style: ui.Style, text: string, cx, y: f32, color: rl.Color) {
	ui.write(u, style, text, {cx - ui.width_of(u, style, text) / 2, y}, color)
}

@(private = "file")
ssf3_text_right :: proc(u: ^ui.Ui, style: ui.Style, text: string, right, y: f32, color: rl.Color) {
	ui.write(u, style, text, {right - ui.width_of(u, style, text), y}, color)
}

@(private = "file")
ssf3_text_mid_fit :: proc(u: ^ui.Ui, style: ui.Style, text: string, cx, y, width: f32, color: rl.Color) {
	fitted := ssf3_fit(u, style, text, width)
	ui.write(u, style, fitted, {cx - ui.width_of(u, style, fitted) / 2, y}, color)
}

@(private = "file")
ssf3_player_look :: proc(match: ^Match) -> sim.Look {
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

// A fighter's gostek: the player's own look if they're in the world, else the local
// player's; empty-handed (the minigame is fists, not guns).
@(private = "file")
ssf3_dress :: proc(match: ^Match, slot: u8) -> draw.Dress {
	dress := draw.Dress{
		look          = ssf3_player_look(match),
		primary       = .Punch,
		secondary     = .Punch,
		grenade_color = match.config.graphics.grenade_color,
	}
	if int(slot) < sim.MAX_PLAYERS {
		soldier := &match.game.world.soldiers[slot]
		if soldier.active do dress.look = soldier.player.look
	}
	return dress
}

// The pose and 1-based animation frame for a fighter's frame.
@(private = "file")
ssf3_pose_of :: proc(f: ^net.SSF3_Fighter_Frame, seconds: f32) -> (pose: draw.Fighter_Pose, frame: i32) {
	if f.state == .KO do return .KO, i32(26)
	if f.state == .Hit || f.hitstun > 0 {
		// hitstun counts down from ~22: the recoil plays out as it does
		return .Hit, i32(1 + clamp(22 - min(int(f.timer), 22), 0, 20))
	}
	#partial switch f.state {
	case .Attack:
		heavy := f.attack == .Heavy || (f.attack == .Special && (f.character == .Ken || f.character == .Blanka))
		if heavy do return .Attack_Heavy, i32(1 + clamp(int(f.timer), 0, 20))
		return .Attack_Light, i32(1 + clamp(int(f.timer), 0, 17))
	case .Block:
		return .Block, i32(1 + clamp(int(f.timer), 0, 10))
	case .Jump:
		return .Jump, i32(1 + int(seconds * 30) % 18)
	case .Crouch:
		return .Crouch, i32(15)
	case .Walk:
		return .Walk, i32(1 + int(seconds * 28) % 38)
	case .Idle:
		return .Stand, i32(1)
	}
	return .Stand, i32(1)
}

@(private = "file")
ssf3_projectile_color :: proc(kind: u8) -> rl.Color {
	switch kind {
	case 0: return {120, 180, 255, 255} // Ryu's Hadouken
	case 1: return {255, 130, 70, 255}
	case 2: return {112, 224, 128, 255} // Blanka's Electric Thunder
	case 3: return {240, 200, 84, 255} // Dhalsim's Yoga Fire
	}
	return {236, 239, 244, 255}
}

@(private = "file")
ssf3_draw_hp_bar :: proc(u: ^ui.Ui, x, y, w, h: f32, health: int, reverse: bool) {
	pct := clamp(f32(health) / 100.0, 0, 1)
	ui.box(u, x, y, w, h, SSF3_HP_BG, ui.BORDER_HOT)
	if pct <= 0 do return
	inner_x, inner_y := x + 2, y + 2
	inner_w, inner_h := w - 4, h - 4
	fw := inner_w * pct
	fx := inner_x + inner_w - fw if reverse else inner_x
	col := SSF3_HP_GOOD
	if pct <= 0.25 {
		col = SSF3_HP_LOW
	} else if pct <= 0.5 {
		col = SSF3_HP_WARN
	}
	ui.rrect(u, fx, inner_y, fw, inner_h, 2, col)
	ui.rrect(u, fx, inner_y, fw, inner_h * 0.35, 2, {255, 255, 255, 36})
}

@(private = "file")
ssf3_draw_button :: proc(u: ^ui.Ui, b: Ssf3_Box, label: string, primary, enabled, hovered: bool) {
	fill, border, text := ui.CONTROL, ui.BORDER_HOT, ui.TEXT
	if !enabled {
		fill, border, text = ui.DISABLED, ui.DISABLED_EDGE, ui.FAINT
	} else if primary {
		fill, border = ui.ACCENT_HOT if hovered else ui.ACCENT, ui.ACCENT
	} else if hovered {
		fill, border = ui.CONTROL_HOT, ui.BORDER_HOT
	}
	ui.box(u, b.x, b.y, b.w, b.h, fill, border)
	ssf3_text_mid(u, ui.BOLD, label, b.x + b.w / 2, b.y + (b.h - ui.height_of(u, ui.BOLD)) / 2, ui.TEXT if primary else text)
}

// One fighter on the stage: shadow, gostek in its pose, and the hit or block reaction.
// The server owns positions; the small lunge/recoil offset is only the animation.
@(private = "file")
ssf3_draw_fighter :: proc(match: ^Match, u: ^ui.Ui, l: ^SSF3_Layout, ff: ^net.SSF3_Fighter_Frame, seconds: f32) {
	dir := f32(-1) if ff.facing_left else f32(1)
	lunge := f32(0)
	if ff.state == .Attack {
		switch ff.attack {
		case .Light:   lunge = 6
		case .Heavy:   lunge = 12
		case .Special: lunge = 10
		case .None:
		}
	} else if ff.state == .Hit || ff.hitstun > 0 {
		lunge = -5
	}
	sx := l.stage_x0 + clamp(ff.x, 0, 1000) * l.k + dir * lunge
	sy := l.ground_y - clamp(ff.y, 0, 400) * l.y_scale

	// Shadow, smaller and fainter as it leaves the ground.
	air := clamp(clamp(ff.y, 0, 400) / 260, 0, 1)
	sh := 1 - air * 0.6
	ui.rrect(u, sx - 22 * sh, l.ground_y - 4, 44 * sh, 8, 4, {0, 0, 0, u8(115 * sh)})

	hit := ff.state == .Hit || ff.hitstun > 0
	guard := ff.state == .Block || ff.blocking
	if hit {
		ui.glow(u, sx, sy - l.fig_h * 0.5, 40, {255, 96, 64, 100})
	} else if guard {
		ui.glow(u, sx + dir * 16, sy - l.fig_h * 0.55, 34, {88, 162, 255, 90})
	}

	pose, frame := ssf3_pose_of(ff, seconds)
	if match.honour_previewed && match.honour_preview.animations != nil {
		at := [2]f32{u.origin.x + sx * u.scale, u.origin.y + sy * u.scale}
		rlgl.PushMatrix()
		draw.draw_fighter_preview(&match.honour_preview, ssf3_dress(match, ff.slot), at, l.fig_scale * u.scale, ff.facing_left, pose, frame)
		rlgl.PopMatrix()
		rlgl.DisableBackfaceCulling() // the overlay's shapes are wound either way
	}

	if hit {
		// a white-hot flash on the body while the hitstun lasts
		flash := f32(0.45 + 0.35 * abs(math.sin(rl.GetTime() * 26)))
		ui.rrect(u, sx - 17, sy - l.fig_h * 0.92, 34, l.fig_h * 0.9, 6, {255, 210, 190, u8(90 * flash)})
	} else if guard {
		fx := sx + dir * 20
		ui.rrect(u, fx - 5, sy - l.fig_h * 0.8, 10, l.fig_h * 0.64, 5, {104, 176, 255, 150})
		ui.rrect(u, fx - 2, sy - l.fig_h * 0.74, 4, l.fig_h * 0.52, 2, {222, 242, 255, 205})
	}
}

@(private = "file")
ssf3_draw_top :: proc(u: ^ui.Ui, l: ^SSF3_Layout, state: ^net.Msg_SSF3_State, frame: ^net.Msg_SSF3_Frame, timer: u16) {
	view_w := l.w
	ui.write(u, SSF3_TITLE, "SSF3", {SSF3_MARGIN, 4}, ui.ACCENT)
	title_w := ui.width_of(u, SSF3_TITLE, "SSF3")
	ui.write(u, ui.TINY, "1v1 FIGHTING · WAITING ROOM", {SSF3_MARGIN + title_w + 10, 13}, ui.MUTED)

	phase := online.ssf3_phase_text(state.phase)
	if state.phase == .Countdown || state.phase == .Fighting || state.phase == .Round_End {
		phase = fmt.tprintf("ROUND %d / 3  ·  %s", state.round, phase)
	}
	ssf3_text_right(u, ui.BOLD, phase, view_w - SSF3_MARGIN, 9, ui.TEXT)

	show_bars := state.phase != .Waiting && state.phase != .Inactive
	cx := l.cx
	if show_bars {
		left_x1 := cx - 44
		right_x0 := cx + 44
		ssf3_draw_hp_bar(u, SSF3_MARGIN, 32, left_x1 - SSF3_MARGIN, 16, int(frame.fighters[0].health), false)
		ssf3_draw_hp_bar(u, right_x0, 32, view_w - SSF3_MARGIN - right_x0, 16, int(frame.fighters[1].health), true)
		ui.box(u, cx - 36, 25, 72, 49, {12, 15, 24, 245}, ui.BORDER_HOT)
		big, small: string
		switch state.phase {
		case .Countdown:
			big = fmt.tprintf("%d", online.ssf3_countdown(timer))
			small = fmt.tprintf("ROUND %d", state.round)
		case .Fighting:
			big = online.ssf3_clock(timer)
			small = fmt.tprintf("ROUND %d", state.round)
		case .Round_End:
			ko := frame.fighters[0].state == .KO || frame.fighters[1].state == .KO ||
				frame.fighters[0].health == 0 || frame.fighters[1].health == 0
			big = "KO" if ko else "TIME"
			small = fmt.tprintf("ROUND %d", state.round)
		case .Match_End:
			big, small = "END", "MATCH"
		case .Inactive, .Waiting:
		}
		big_col := ui.ACCENT if state.phase == .Countdown || state.phase == .Round_End else ui.TEXT
		ssf3_text_mid(u, SSF3_TIMER, big, cx, 29, big_col)
		ssf3_text_mid(u, ui.TINY, small, cx, 60, ui.MUTED)
	} else {
		ssf3_text_mid(u, SSF3_NAME, "VS", cx, 42, ui.MUTED)
	}

	for side in 0 ..< 2 {
		f := &frame.fighters[side]
		champ := ssf3_side_is_champion(state, f)
		name := ssf3_side_name(state, f)
		waiting_slot := side == 1 && state.phase == .Waiting
		if waiting_slot do name = "Waiting for a challenger"
		info := online.ssf3_fighter_info(f.character)
		rounds := ssf3_side_rounds(state, f)
		pip_y := f32(51)
		for p in 0 ..< 2 {
			on := int(rounds) > p
			px := SSF3_MARGIN + f32(p) * 11 if side == 0 else view_w - SSF3_MARGIN - 8 - f32(1 - p) * 11
			ui.rrect(u, px, pip_y, 8, 8, 2, SSF3_PIP_ON if on else SSF3_PIP_OFF)
		}
		role := "CHAMPION" if champ else "CHALLENGER"
		role_col := ui.ACCENT if champ else ui.MUTED
		if side == 0 {
			ui.write(u, ui.TINY, role, {SSF3_MARGIN + 28, pip_y - 1}, role_col)
		} else {
			ssf3_text_right(u, ui.TINY, role, view_w - SSF3_MARGIN - 28, pip_y - 1, role_col)
		}
		avail := (cx - 44) - SSF3_MARGIN
		if waiting_slot {
			if side == 0 {
				ui.write(u, SSF3_NAME, ssf3_fit(u, SSF3_NAME, name, avail), {SSF3_MARGIN, 64}, ui.TEXT)
			} else {
				ssf3_text_right(u, SSF3_NAME, ssf3_fit(u, SSF3_NAME, name, avail), view_w - SSF3_MARGIN, 64, ui.MUTED)
			}
			continue
		}
		tag := fmt.tprintf(" · %s", info.name)
		tag_col := rl.Color(info.color)
		tag_w := ui.width_of(u, SSF3_NAME, tag)
		name_fit := ssf3_fit(u, SSF3_NAME, name, avail - tag_w)
		nw := ui.width_of(u, SSF3_NAME, name_fit)
		if side == 0 {
			ui.write(u, SSF3_NAME, name_fit, {SSF3_MARGIN, 64}, ui.TEXT)
			ui.write(u, SSF3_NAME, tag, {SSF3_MARGIN + nw, 64}, tag_col)
		} else {
			right := view_w - SSF3_MARGIN
			ui.write(u, SSF3_NAME, name_fit, {right - tag_w - nw, 64}, ui.TEXT)
			ui.write(u, SSF3_NAME, tag, {right - tag_w, 64}, tag_col)
		}
	}

	qcol := ui.ACCENT if state.queue_count > 0 else ui.MUTED
	ui.write(u, ui.TINY, ssf3_fit(u, ui.TINY, online.ssf3_queue_text(state), view_w - 2 * SSF3_MARGIN), {SSF3_MARGIN, 85}, qcol)
	ui.rule(u, SSF3_MARGIN, view_w - SSF3_MARGIN, 97, ui.LINE)
}

@(private = "file")
ssf3_draw_stage :: proc(match: ^Match, u: ^ui.Ui, l: ^SSF3_Layout, state: ^net.Msg_SSF3_State, frame: ^net.Msg_SSF3_Frame, timer: u16, seconds: f32) {
	view_w := l.w
	cx := l.cx
	if !match.honour_previewed {
		draw.preview_load(&match.honour_preview, match.mod)
		match.honour_previewed = true
	}

	if state.phase == .Waiting {
		if state.champion.slot != net.SSF3_NO_SLOT {
			champ := net.SSF3_Fighter_Frame{
				slot        = state.champion.slot,
				character   = state.champion.fighter,
				x           = 300,
				y           = 0,
				facing_left = false,
				health      = 100,
				state       = .Idle,
			}
			ssf3_draw_fighter(match, u, l, &champ, seconds)
		}
		// the challenger's empty place on the other side
		px := l.stage_x0 + 700 * l.k
		ui.box(u, px - 26, l.ground_y - l.fig_h, 52, l.fig_h, {16, 15, 26, 170}, {255, 255, 255, 30})
		ssf3_text_mid(u, SSF3_BIG, "?", px, l.ground_y - l.fig_h * 0.74, {255, 255, 255, 58})

		ssf3_text_mid(u, SSF3_NAME, "WAITING FOR A CHALLENGER", cx, 136, ui.ACCENT)
		ssf3_text_mid_fit(u, ui.BODY, "First to join challenges the champion. Winner stays; the loser may re-queue.", cx, 158, view_w - 2 * SSF3_MARGIN, ui.MUTED)
		return
	}

	for side in 0 ..< 2 {
		ff := &frame.fighters[side]
		if ff.slot == net.SSF3_NO_SLOT && state.phase != .Match_End do continue
		ssf3_draw_fighter(match, u, l, ff, seconds)
	}

	for &p in frame.projectiles {
		if !p.active do continue
		sx := l.stage_x0 + clamp(p.x, -80, 1080) * l.k
		sy := l.ground_y - clamp(p.y, 0, 400) * l.y_scale
		owner := clamp(int(p.owner), 0, 1)
		dir := f32(-1) if frame.fighters[owner].facing_left else f32(1)
		col := ssf3_projectile_color(p.kind)
		ui.glow(u, sx, sy, 26, {col.r, col.g, col.b, 92})
		ui.rrect(u, sx - dir * 24 - 5, sy - 4, 10, 8, 4, {col.r, col.g, col.b, 90})
		ui.rrect(u, sx - dir * 13 - 4, sy - 5, 8, 10, 4, {col.r, col.g, col.b, 150})
		ui.circle(u, sx, sy, 8, col)
		ui.circle(u, sx, sy, 4, {255, 255, 255, 235})
	}

	// The combo counter, over the fighter landing the hits.
	combo := max(int(frame.fighters[0].combo), int(frame.fighters[1].combo))
	if state.phase == .Fighting && combo >= 2 {
		side := 0 if frame.fighters[0].state == .Attack || frame.fighters[1].state != .Attack else 1
		ff := &frame.fighters[side]
		dir := f32(-1) if ff.facing_left else f32(1)
		px := l.stage_x0 + clamp(ff.x, 0, 1000) * l.k + dir * 10
		py := l.ground_y - clamp(ff.y, 0, 400) * l.y_scale - l.fig_h - 28
		py = max(py, 112)
		text := fmt.tprintf("%d HIT COMBO", combo)
		tw := ui.width_of(u, SSF3_NAME, text) + 20
		ui.rrect(u, px - tw / 2, py - 2, tw, 21, 5, {20, 14, 24, 225})
		ssf3_text_mid(u, SSF3_NAME, text, px, py + 1, ui.ACCENT)
	}

	switch state.phase {
	case .Countdown:
		bw := f32(250)
		ui.box(u, cx - bw / 2, 130, bw, 94, {8, 10, 17, 210}, ui.ACCENT)
		ssf3_text_mid(u, SSF3_BIG, fmt.tprintf("%d", online.ssf3_countdown(timer)), cx, 136, ui.ACCENT)
		ssf3_text_mid(u, SSF3_NAME, fmt.tprintf("ROUND %d  ·  GET READY", state.round), cx, 197, ui.TEXT)
	case .Fighting:
		if timer + 45 > online.SSF3_ROUND_TICKS {
			ui.rrect(u, cx - 70, 128, 140, 38, 8, {8, 10, 17, 190})
			ssf3_text_mid(u, SSF3_BIG, "FIGHT!", cx, 130, ui.ACCENT)
		}
	case .Round_End:
		h0, h1 := int(frame.fighters[0].health), int(frame.fighters[1].health)
		ko := frame.fighters[0].state == .KO || frame.fighters[1].state == .KO || h0 == 0 || h1 == 0
		bw := f32(370)
		by := f32(128)
		ui.box(u, cx - bw / 2, by, bw, 84, {8, 10, 17, 222}, ui.ACCENT)
		ssf3_text_mid(u, ui.SECTION, fmt.tprintf("ROUND %d  ·  %s", state.round, "KO!" if ko else "TIME!"), cx, by + 9, ui.WARN if ko else ui.MUTED)
		headline := "DRAW ROUND"
		if h0 > h1 {
			headline = fmt.tprintf("%s TAKES THE ROUND", ssf3_side_name(state, &frame.fighters[0]))
		} else if h1 > h0 {
			headline = fmt.tprintf("%s TAKES THE ROUND", ssf3_side_name(state, &frame.fighters[1]))
		}
		ssf3_text_mid_fit(u, SSF3_NAME, headline, cx, by + 32, bw - 24, ui.TEXT)
		decided := state.champion_rounds >= 2 || state.challenger_rounds >= 2 || state.round >= 3
		ssf3_text_mid(u, ui.TINY, "Match result coming up..." if decided else "Next round starting...", cx, by + 59, ui.MUTED)
	case .Match_End:
		pw := min(f32(440), view_w - 2 * SSF3_MARGIN)
		px := cx - pw / 2
		py := f32(118)
		ph := f32(158)
		ui.box(u, px, py, pw, ph, {8, 10, 17, 240}, ui.ACCENT)
		ssf3_text_mid(u, ui.SECTION, "MATCH RESULT", cx, py + 9, ui.ACCENT)
		if state.winner_slot != net.SSF3_NO_SLOT {
			wname := utils.short_string_text(&state.winner_name)
			lname := utils.short_string_text(&state.loser_name)
			wf := online.ssf3_fighter_name(state.winner_fighter)
			lf := online.ssf3_fighter_name(state.loser_fighter)
			ssf3_text_mid_fit(u, SSF3_NAME, fmt.tprintf("%s WINS", wname), cx, py + 28, pw - 24, ui.TEXT)
			ssf3_text_mid_fit(u, ui.BODY, fmt.tprintf("%s (%s) defeated %s (%s)", wname, wf, lname, lf), cx, py + 48, pw - 24, ui.MUTED)
			ssf3_text_mid(u, ui.BOLD, fmt.tprintf("ROUNDS  %d - %d", state.champion_rounds, state.challenger_rounds), cx, py + 67, ui.TEXT)
			if state.winner_mmr > 0 {
				sign := "+" if state.winner_gain >= 0 else ""
				ssf3_text_mid_fit(u, ui.BOLD, fmt.tprintf("WINNER MMR  %d  (%s%d)   ·   LOSER MMR  %d", state.winner_mmr, sign, state.winner_gain, state.loser_mmr), cx, py + 88, pw - 24, ui.GOOD)
			} else {
				ssf3_text_mid(u, ui.BODY, "Unrated match — no MMR recorded", cx, py + 88, ui.MUTED)
			}
		} else {
			cname := utils.short_string_text(&state.champion.name)
			cf := online.ssf3_fighter_name(state.champion.fighter)
			ssf3_text_mid(u, SSF3_NAME, "DRAW", cx, py + 30, ui.TEXT)
			ssf3_text_mid_fit(u, ui.BODY, fmt.tprintf("No rating change — %s (%s) stays champion", cname, cf), cx, py + 54, pw - 24, ui.MUTED)
		}
		next_text := "Waiting for a challenger..."
		if state.queue_count > 0 do next_text = fmt.tprintf("Next challenger steps up in %ds", online.ssf3_countdown(timer))
		ssf3_text_mid(u, ui.TINY, next_text, cx, py + ph - 24, ui.TEXT)
	case .Inactive, .Waiting:
	}
}

@(private = "file")
ssf3_draw_controls :: proc(match: ^Match, u: ^ui.Ui, l: ^SSF3_Layout, state: ^net.Msg_SSF3_State) {
	view_w := l.w
	interactive := !hud.menus_any_open(&match.hud.menus) && !match.in_settings
	point := match.input.cursor

	// What I am in SSF3, and what the picker does.
	ui.write(u, ui.TINY, "YOUR FIGHTER", {SSF3_MARGIN, 332}, ui.FAINT)
	label_w := ui.width_of(u, ui.TINY, "YOUR FIGHTER")
	note_max := view_w - 2 * SSF3_MARGIN - label_w - 16
	role_col := ui.ACCENT if l.role != .None else ui.MUTED
	if l.role == .None && l.note_warn do role_col = ui.WARN
	ssf3_text_right(u, ui.BODY, ssf3_fit(u, ui.BODY, l.role_note, note_max), view_w - SSF3_MARGIN, 328, role_col)

	// The four fighters: name, special, and its keys. Locked during a fight.
	for fighter in net.SSF3_Fighter {
		i := int(fighter)
		b := l.chips[i]
		chosen := l.selected == fighter
		enabled := l.picker_enabled
		hot := interactive && enabled && ssf3_inside(point, b.x, b.y, b.w, b.h)
		fill, border := ui.CONTROL, ui.BORDER_HOT
		if chosen {
			fill, border = ui.ACCENT_SOFT, ui.ACCENT
		} else if hot {
			fill, border = ui.CONTROL_HOT, ui.BORDER_HOT
		}
		if !enabled do fill, border = ui.DISABLED, ui.DISABLED_EDGE
		ui.box(u, b.x, b.y, b.w, b.h, fill, border)
		info := online.ssf3_fighter_info(fighter)
		col := rl.Color(info.color)
		if !enabled && !chosen do col = {col.r, col.g, col.b, 120}
		ui.rrect(u, b.x + 6, b.y + 7, 3, b.h - 14, 1.5, col)
		tx, tw := b.x + 14, b.w - 22
		ui.write(u, SSF3_CHIP_NAME, ssf3_fit(u, SSF3_CHIP_NAME, info.name, tw), {tx, b.y + 4}, ui.TEXT if enabled || chosen else ui.FAINT)
		ui.write(u, ui.TINY, ssf3_fit(u, ui.TINY, info.special, tw), {tx, b.y + 18}, col)
		ui.write(u, ui.TINY, ssf3_fit(u, ui.TINY, info.hint, tw), {tx, b.y + 30}, ui.MUTED if enabled || chosen else ui.FAINT)
	}

	// The picked fighter's special, in full, beside the buttons.
	sel := online.ssf3_fighter_info(l.selected)
	hint := fmt.tprintf("%s: %s — %s", sel.name, sel.special, sel.hint)
	ui.write(u, ui.BODY, ssf3_fit(u, ui.BODY, hint, l.join.x - 12 - SSF3_MARGIN), {SSF3_MARGIN, 400}, ui.TEXT)

	join_hot := interactive && l.join_enabled && ssf3_inside(point, l.join.x, l.join.y, l.join.w, l.join.h)
	leave_hot := interactive && l.leave_enabled && ssf3_inside(point, l.leave.x, l.leave.y, l.leave.w, l.leave.h)
	ssf3_draw_button(u, l.join, "JOIN CHALLENGER QUEUE", l.join_enabled, l.join_enabled, join_hot)
	ssf3_draw_button(u, l.leave, "LEAVE SSF3", l.leave_enabled && !l.join_enabled, l.leave_enabled, leave_hot)

	if l.note != "" {
		ui.write(u, ui.TINY, ssf3_fit(u, ui.TINY, l.note, view_w - 2 * SSF3_MARGIN), {SSF3_MARGIN, 426}, ui.WARN if l.note_warn else ui.MUTED)
	}

	ui.rule(u, SSF3_MARGIN, view_w - SSF3_MARGIN, 438, ui.LINE)
	help1 := "CONTROLS  A/D move · W jump · S crouch · J light · K heavy · L block · Forward = toward opponent · Esc menu"
	help2 := "SPECIALS  Ryu Down,Forward+J Hadouken · Ken Forward,Down+K Shoryuken"
	help3 := "Blanka Down,Down+J Electric Thunder · Dhalsim Back,Down+K Yoga Fire"
	ui.write(u, ui.TINY, ssf3_fit(u, ui.TINY, help1, view_w - 2 * SSF3_MARGIN), {SSF3_MARGIN, 442}, ui.MUTED)
	ui.write(u, ui.TINY, ssf3_fit(u, ui.TINY, help2, view_w - 2 * SSF3_MARGIN), {SSF3_MARGIN, 453}, ui.FAINT)
	ui.write(u, ui.TINY, ssf3_fit(u, ui.TINY, help3, view_w - 2 * SSF3_MARGIN), {SSF3_MARGIN, 464}, ui.FAINT)
}

// The full-screen SSF3 overlay: replaces the HUD and the gather panel while active.
ssf3_draw :: proc(match: ^Match, u: ^ui.Ui, config: ^res.Client_Config) {
	n := match.line
	if n == nil do return
	view_w := u.width
	l := ssf3_overlay_layout(match, view_w)
	state := &n.ssf3
	frame, timer := ssf3_view_frame(n)
	seconds := f32(rl.GetTime())

	// The shapes are wound either way: culling stays off while they are drawn, and the
	// caller flushes the batch before turning it back on (match_draw).
	rlgl.DisableBackfaceCulling()

	// The room: night, two warm/cool glows and the stage's floor, over everything.
	ui.rect(u, 0, 0, view_w, ui.VIEW_HEIGHT, SSF3_BG_BOTTOM)
	ui.shade(u, 0, 0, view_w, ui.VIEW_HEIGHT, SSF3_BG_TOP, SSF3_BG_BOTTOM, false)
	ui.glow(u, view_w * 0.18, SSF3_GROUND_Y, 240, {255, 104, 40, 34})
	ui.glow(u, view_w * 0.82, SSF3_GROUND_Y, 240, {79, 163, 255, 32})
	ui.rrect(u, l.stage_x0 - 12, 100, l.stage_x1 - l.stage_x0 + 24, l.ground_y - 100, 8, SSF3_ARENA_BACK)
	ui.rect(u, l.stage_x0 - 12, 100, 2, l.ground_y - 100, {255, 255, 255, 24})
	ui.rect(u, l.stage_x1 + 10, 100, 2, l.ground_y - 100, {255, 255, 255, 24})
	ui.rect(u, l.stage_x0 - 12, l.ground_y, l.stage_x1 - l.stage_x0 + 24, 2, {255, 255, 255, 38})
	ui.shade(u, 0, l.ground_y + 2, view_w, ui.VIEW_HEIGHT, SSF3_FLOOR_TOP, SSF3_FLOOR_BOTTOM, false)

	ssf3_draw_top(u, &l, state, &frame, timer)
	ssf3_draw_stage(match, u, &l, state, &frame, timer, seconds)
	ssf3_draw_controls(match, u, &l, state)

	// The cursor over the overlay's buttons; when the Escape menu is up, the HUD's own
	// menu drawing puts its pointer on top instead.
	if .Escape not_in match.hud.menus.open && !match.in_settings {
		graphics := &config.graphics
		hud.pointer_draw(u, &match.hud.art, match.input.cursor, rl.Color(graphics.cursor_color), f32(clamp(graphics.cursor_size, 50, 200)) / 100)
		rl.EndBlendMode() // the pointer's picture is premultiplied; the shapes are not
	}
}
