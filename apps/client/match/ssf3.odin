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
//     while the server says SSF3 is active. Behind the fight is the supplied Soldat map
//     image (data/ssf3/background.png: the beach huts, tree, people and wooden deck),
//     fitted whole (contained, never cropped) in the arena band and bottom-aligned so the
//     lowest visible deck line is the fighters' floor; neon arcade colours and bands keep
//     the HUD and controls
//     readable. It is always this image, whatever map the waiting room is playing, and
//     does not use the minimap. The fighter floor is halfway between the old deck line
//     and the picture bottom. The stage is server x 0..2000 (heights up to 800).
//   - The two fighters' gosteks on that stage (from Msg_SSF3_Frame's positions): the server
//     runs the real Soldat movement at 2x horizontal motion, with 6x gravity, 4x stronger
//     side-jump lift and the speed burst on the normal jet/backflip, and
//     sends the exact legs and body animations and jetting flame; SSF3 adds the melee
//     buttons, hit detection (punches/powers combine with movement, rolls and air and
//     keep the gostek's pose/position), projectiles from the hands,
//     the U secondary power, hit/block flashes, projectiles, power cooldown, health and
//     round wins, names and fighter names, timer/countdown, combo counter, round and
//     match results with MMR, the challenger queue, the fighter picker and the JOIN
//     CHALLENGER QUEUE / LEAVE SSF3 buttons.
//   - While SSF3 is active the ordinary Soldat gameplay input is gated: keys go to the
//     fight from the SSF3 section of the Keybinds page (config.ssf3_binds; by default WASD
//     and arrows move/jump/crouch, LMB light, RMB jet, MMB secondary, M4 heavy, M5 block,
//     X prone, with J/K/U/L and Shift as alternates; sent every tick as Msg_SSF3_Input to
//     the server, never positions), and nothing shoots or votes. The jet and prone held
//     bits go in the input's extra bits. The mouse cursor's side of the fighter is
//     sent as the aim bits, so Soldat-style mouse aim turns the fighter; over the fighter
//     the server's auto-facing stands. Chat still works over the overlay (T public, Y
//     team, / command; the prompt has the keys and the fight input goes neutral while
//     typing), and the Escape menu and voice push-to-talk keep working.
//   - Practice: the waiting champion can start a solo practice against an idle Training
//     Dummy (PRACTICE / STOP PRACTICE; no rating, no round end, a KO resets both). The
//     picker stays open for the champion during practice; the top shows PRACTICE instead
//     of the clock and the dummy side reads Training Dummy. A real player joining ends
//     practice and starts a rated match. The Soldat deck stage stays the same.
//   - A gather-queue strip under the top HUD says where the public queue stands (the
//     mini-game ends when a gather starts at 6); recent chat lines and the prompt draw
//     over the arena and controls.
//   - The SSF3 block above the deathmatch in the idle queue panel, and the same
//     picker/join used on the Gather page, come from online/ssf3.odin's helpers.

SSF3_MARGIN :: f32(12)          // top and controls margins
SSF3_STAGE_MAX_X :: f32(2000)   // the server's stage: x 0..2000, start 500 / 1500
SSF3_STAGE_MAX_Y :: f32(800)    // the client clamps heights here
SSF3_STRIP_Y :: f32(98)         // the gather-queue strip, under the top HUD's rule
SSF3_STRIP_H :: f32(16)
SSF3_ARENA_TOP :: f32(114)      // under the strip, the health bars, queue and status
SSF3_CONTROLS_Y :: f32(382)     // the controls panel below the full backdrop
SSF3_FIGHTER_SCALE :: f32(3.35) // gostek ~26 world units tall -> ~87 units on the stage
SSF3_CHIP_H :: f32(34)
SSF3_CHIP_GAP :: f32(4)
SSF3_POWER_W :: f32(98)
SSF3_POWER_H :: f32(19)
// The SSF3 stage's backdrop: the supplied Soldat map image (1926x686) with the beach huts,
// tree, crowd and wooden deck. It is fitted whole (contained, never cropped) into the
// arena band between the top HUD and the controls, horizontally centred and bottom-aligned;
// the fighters' floor is halfway between the old deck line and the picture bottom, so the
// entire picture stays visible. Always this image, whatever the waiting room's map.
SSF3_BG_IMAGE :: "data/ssf3/background.png"
SSF3_BG_ASPECT :: f32(1926.0 / 686.0)
SSF3_BG_FEET :: f32((505.0 + 686.0) / (2.0 * 686.0)) // halfway between the old deck line and the image bottom
SSF3_AIM_DEADZONE :: f32(6)        // cursor units either side of the fighter that leave auto-facing

// The backdrop picture, loaded once on the first SSF3 frame and kept for the session; none
// (id 0) when the picture is missing, and the backdrop falls back to the night gradient.
@(private = "file")
ssf3_bg_texture: rl.Texture2D
@(private = "file")
ssf3_bg_loaded: bool

@(private = "file")
ssf3_background_texture :: proc() -> rl.Texture2D {
	if !ssf3_bg_loaded {
		ssf3_bg_loaded = true
		image := rl.LoadImage(SSF3_BG_IMAGE)
		if image.data != nil {
			tex := rl.LoadTextureFromImage(image)
			rl.UnloadImage(image)
			if tex.id != 0 {
				rl.GenTextureMipmaps(&tex) // drawn at 640..1280 wide from 1926
				rl.SetTextureFilter(tex, .TRILINEAR)
				rl.SetTextureWrap(tex, .CLAMP)
				ssf3_bg_texture = tex
			}
		}
	}
	return ssf3_bg_texture
}

// The overlay's own lettering, on top of the ui's styles.
SSF3_TITLE :: ui.Style{.Display, 16, 0.03}
SSF3_TIMER :: ui.Style{.Bold, 23, 0.02}
SSF3_BIG :: ui.Style{.Bold, 34, 0.04}
SSF3_NAME :: ui.Style{.Bold, 12.5, 0.01}
SSF3_CHIP_NAME :: ui.Style{.Bold, 10.5, 0.01}
SSF3_HELP :: ui.Style{.Regular, 9.0, 0} // the selected fighter's superpower line
SSF3_CHIP_LINE :: ui.Style{.Regular, 8.0, 0} // a fighter chip's primary and secondary names

// Arcade palette for the fighting screen: neon cyan/magenta/yellow over deep purple,
// separate from the menu's ember accent.
SSF3_CYAN :: rl.Color{0, 238, 255, 255}
SSF3_CYAN_HOT :: rl.Color{130, 250, 255, 255}
SSF3_MAGENTA :: rl.Color{255, 64, 176, 255}
SSF3_MAGENTA_HOT :: rl.Color{255, 128, 210, 255}
SSF3_YELLOW :: rl.Color{255, 226, 74, 255}
SSF3_ORANGE :: rl.Color{255, 138, 44, 255}
SSF3_LIME :: rl.Color{114, 255, 134, 255}
SSF3_PURPLE :: rl.Color{150, 92, 255, 255}
SSF3_PANEL :: rl.Color{22, 10, 48, 236}
SSF3_PANEL_HOT :: rl.Color{46, 22, 88, 245}
SSF3_PANEL_LINE :: rl.Color{120, 82, 255, 190}
SSF3_BG_TOP :: rl.Color{24, 8, 56, 255}
SSF3_BG_BOTTOM :: rl.Color{5, 4, 18, 255}
SSF3_ARENA_BACK :: rl.Color{16, 8, 38, 150}
SSF3_FLOOR_TOP :: rl.Color{20, 10, 44, 255}
SSF3_FLOOR_BOTTOM :: rl.Color{6, 4, 18, 255}
SSF3_HP_BG :: rl.Color{26, 12, 46, 255}
SSF3_HP_GOOD :: rl.Color{0, 232, 255, 255}
SSF3_HP_WARN :: rl.Color{255, 226, 74, 255}
SSF3_HP_LOW :: rl.Color{255, 64, 176, 255}
SSF3_PIP_ON :: rl.Color{255, 226, 74, 255}
SSF3_PIP_OFF :: rl.Color{62, 38, 96, 255}
SSF3_POWER_READY :: rl.Color{255, 226, 74, 255}
SSF3_POWER_CHARGING :: rl.Color{176, 112, 70, 255}
SSF3_TEXT :: rl.Color{246, 242, 255, 255}
SSF3_MUTED :: rl.Color{188, 170, 232, 255}
SSF3_FAINT :: rl.Color{126, 108, 180, 255}

// A box in the overlay's layout (view units).
Ssf3_Box :: struct {
	x, y, w, h: f32,
}

// What the overlay heard of each fighter on the previous frame, so each super power,
// hit/block and KO sound plays once when it happens.
SSF3_Sfx_Heard :: struct {
	valid:  bool,
	attack: net.SSF3_Attack,
	health: int,
	state:  net.SSF3_Fighter_State,
}

// The sound for a frame's super move: Special is the selected primary and Secondary the
// selected U power (the frame carries both, including the offline custom loadout).
@(private = "file")
ssf3_power_sound :: proc(ff: ^net.SSF3_Fighter_Frame) -> string {
	if ff.attack == .Special {
		switch ff.primary_power {
		case .Hadouken:         return "ssf3_hadouken.wav"
		case .Shoryuken:        return "ssf3_shoryuken.wav"
		case .Electric_Thunder: return "ssf3_electric.wav"
		case .Yoga_Fire:        return "ssf3_yoga_fire.wav"
		}
	} else {
		switch ff.secondary_power {
		case .Shoryuken:      return "ssf3_shoryuken.wav"
		case .Hadouken:       return "ssf3_hadouken.wav"
		case .Rolling_Attack: return "ssf3_rolling.wav"
		case .Yoga_Flame:     return "ssf3_yoga_flame.wav"
		}
	}
	return "ssf3_hit.wav"
}

@(private = "file")
ssf3_play_sounds :: proc(match: ^Match, state: ^net.Msg_SSF3_State, frame: ^net.Msg_SSF3_Frame) {
	if state.phase == .Waiting || state.phase == .Inactive {
		match.ssf3_sfx = {}
		return
	}
	if match.sounds == nil do return
	for side in 0 ..< 2 {
		ff := &frame.fighters[side]
		heard := &match.ssf3_sfx[side]
		if !heard.valid {
			heard^ = {valid = true, attack = ff.attack, health = int(ff.health), state = ff.state}
			continue
		}
		if ff.attack != heard.attack && (ff.attack == .Special || ff.attack == .Secondary) {
			sound.sound_flat(match.sounds, ssf3_power_sound(ff))
		}
		if int(ff.health) < heard.health {
			blocked := ff.state == .Block || ff.blocking
			sound.sound_flat(match.sounds, "ssf3_block.wav" if blocked else "ssf3_hit.wav")
		}
		if ff.state == .KO && heard.state != .KO {
			sound.sound_flat(match.sounds, "ssf3_ko.wav")
		}
		heard.attack = ff.attack
		heard.health = int(ff.health)
		heard.state = ff.state
	}
}

// Whether the offline training SSF3 screen is running on this machine.
ssf3_offline_active :: proc(match: ^Match) -> bool {
	return match.mode == .Offline && match.ssf3_offline.active
}

// Whether the SSF3 screen owns this player's match. Offline training always does. Online,
// an SSF3 participant or queued player sees it; otherwise a running deathmatch (or a
// deathmatch place) keeps that player on the deathmatch screen, and the two mini-games
// can run side by side. A player in neither sees SSF3 while the deathmatch is idle.
ssf3_overlay_visible :: proc(ssf3: ^net.Msg_SSF3_State, ssf3_known: bool, gather: ^net.Msg_Gather_State, gather_known: bool, dm_active: bool, me: u8) -> bool {
	if !ssf3_known || !ssf3.active do return false
	if role, _ := online.ssf3_role_of(ssf3, me); role != .None do return true
	if gather_known && gather.phase == .Idle {
		if gather.dm_joined || dm_active do return false
	}
	return true
}

ssf3_overlay_active :: proc(match: ^Match) -> bool {
	if ssf3_offline_active(match) do return true
	if match.mode != .Online || match.line == nil do return false
	n := match.line
	return ssf3_overlay_visible(&n.ssf3, n.ssf3_known, &n.gather, n.gather_known, gather_dm_active(match), u8(match.me))
}

// The state and frame the overlay reads: the line's online, or the offline simulator's.
ssf3_state_ptr :: proc(match: ^Match) -> ^net.Msg_SSF3_State {
	if ssf3_offline_active(match) do return &match.ssf3_offline.state
	if match.line != nil && match.line.ssf3_known && match.line.ssf3.active do return &match.line.ssf3
	return nil
}

ssf3_frame_view :: proc(match: ^Match) -> (frame: net.Msg_SSF3_Frame, timer: u16) {
	if ssf3_offline_active(match) {
		frame = match.ssf3_offline.frame
		timer = frame.timer_ticks
		return
	}
	if match.line == nil do return
	return ssf3_view_frame(match.line)
}

// ---------------------------------------------------------------------------------
// Actions

// The player picked a primary special or secondary power: always remembered for the
// next join; a participant who is allowed to change now (queue member, waiting champion,
// champion in Match_End, or the champion during practice) also tells the server.
ssf3_send_selection :: proc(match: ^Match) {
	n := match.line
	if n == nil || !n.ssf3_known || !n.ssf3.active do return
	slot := u8(match.me)
	role, _ := online.ssf3_role_of(&n.ssf3, slot)
	if role == .None do return
	if !online.ssf3_can_select(&n.ssf3, true, slot) do return
	online.line_ssf3_action(n, .Select_Fighter, online.ssf3_online_primary_pick(), online.ssf3_online_secondary_pick())
}

ssf3_pick_primary :: proc(match: ^Match, power: net.SSF3_Primary_Power) {
	online.ssf3_online_primary_set(power)
	ssf3_send_selection(match)
}

ssf3_pick_secondary :: proc(match: ^Match, power: net.SSF3_Secondary_Power) {
	online.ssf3_online_secondary_set(power)
	ssf3_send_selection(match)
}

// Join SSF3 with the chosen powers (the first in becomes waiting champion; the second
// starts a match; later joiners enter the challenger queue, the server decides which).
ssf3_join :: proc(match: ^Match) {
	if match.line != nil do online.line_ssf3_action(match.line, .Join, online.ssf3_online_primary_pick(), online.ssf3_online_secondary_pick())
}

// Leave SSF3: the queue, or the champion spot, or a live match (a forfeit).
ssf3_leave :: proc(match: ^Match) {
	if ssf3_offline_active(match) {
		match.request = Leave{}
		return
	}
	if match.line != nil do online.line_ssf3_action(match.line, .Leave, online.ssf3_online_primary_pick(), online.ssf3_online_secondary_pick())
}

// Start or stop solo practice against the Training Dummy: the waiting champion sends
// .Practice; the server toggles it (no rating, the dummy is idle, a real join ends it).
ssf3_practice_toggle :: proc(match: ^Match) {
	if ssf3_offline_active(match) do return
	if match.line != nil do online.line_ssf3_action(match.line, .Practice, online.ssf3_online_primary_pick(), online.ssf3_online_secondary_pick())
}

// ---------------------------------------------------------------------------------
// Input

// The mouse's side of my fighter on the stage: Soldat-style mouse aim. The cursor left or
// right of the fighter's body turns that way (one aim bit overrides the server's
// auto-facing); in the dead zone over the fighter neither bit is sent, so auto-facing
// stands. No aim while a menu or the chat prompt has the mouse.
ssf3_aim :: proc(match: ^Match) -> (left, right: bool) {
	if hud.menus_any_open(&match.hud.menus) || prompt_up(match) do return
	state := ssf3_state_ptr(match)
	if state == nil do return
	slot := u8(match.me)
	side := -1
	if state.champion.slot == slot do side = 0
	else if state.challenger.slot == slot do side = 1
	if side < 0 do return
	frame, _ := ssf3_frame_view(match)
	ff := &frame.fighters[side]
	l := ssf3_overlay_layout(match, match.camera.view.x)
	fx := l.stage_x0 + clamp(ff.x, 0, SSF3_STAGE_MAX_X) * l.k
	dx := match.input.cursor.x - fx
	if dx < -SSF3_AIM_DEADZONE do return true, false
	if dx > SSF3_AIM_DEADZONE do return false, true
	return
}

// The fighting keys held this tick, from the SSF3 section of the Keybinds page
// (config.ssf3_binds): Soldat movement on WASD and the arrows, the powers on the mouse
// (LMB light, RMB jet, MMB secondary, M4 heavy, M5 block), prone on X and the keyboard
// alternates, or whatever the player bound. Plus the mouse's aim side of the fighter.
ssf3_read_keys :: proc(match: ^Match) -> (dir, buttons, extra: u8) {
	binds := match.config.ssf3_binds
	aim_left, aim_right := ssf3_aim(match)
	return online.ssf3_input_bits(
		input.bound_down(binds, "+ssf3_left"),
		input.bound_down(binds, "+ssf3_right"),
		input.bound_down(binds, "+ssf3_jump"),
		input.bound_down(binds, "+ssf3_crouch"),
		input.bound_down(binds, "+ssf3_light"),
		input.bound_down(binds, "+ssf3_heavy"),
		input.bound_down(binds, "+ssf3_block"),
		input.bound_down(binds, "+ssf3_secondary"),
		input.bound_down(binds, "+ssf3_jet"),
		input.bound_down(binds, "+ssf3_prone"),
		input.bound_down(binds, "+ssf3_kick"),
		aim_left,
		aim_right,
	)
}

// Each tick: while a match is being fought and I am one of its two fighters, send the
// held fighting input to the server. Nothing when I am a spectator, the waiting champion
// or queued, and nothing outside the two fighters' phases. While the Escape menu or the
// settings are up a neutral input is sent, so the fighter stands rather than keeps the
// keys held when the menu opened. A click the overlay's own buttons took is no attack.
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
	dir, buttons, extra: u8
	if !match.in_settings && .Escape not_in match.hud.menus.open && !prompt_up(match) && !match.input.clicked {
		dir, buttons, extra = ssf3_read_keys(match)
	}
	online.line_ssf3_input(n, dir, buttons, extra)
}

// The keys read while SSF3 owns the screen: the chat prompt's while a line is typed, the
// Escape menu's own key and the open menu's keys, and the chat/quick-say bindings (T, Y,
// `/`, Alt+letter). Nothing shoots or moves; the mouse still moves the cursor for the
// overlay's buttons and the Escape menu. Voice push-to-talk is read from its key by
// voice_tick, which is untouched.
ssf3_keys :: proc(match: ^Match, config: ^res.Client_Config, sounds: ^sound.Sound) {
	if match.radio.open do match.radio = {cooldown = match.radio.cooldown}
	menus := &match.hud.menus
	if .Weapons in menus.open do hud.menus_show(menus, .Weapons, false)
	if .Team in menus.open do hud.menus_show(menus, .Team, false)
	if .Kick in menus.open do hud.menus_show(menus, .Kick, false)
	if .Map in menus.open do hud.menus_show(menus, .Map, false)
	menu := hud.menus_any_open(menus)
	typing := prompt_up(match)
	if typing do typing = chat_keys(match, config) // false once a click closed it, which the overlay takes
	actions := input.input_poll(&match.input, config, match.camera.view, menu, 0, typing, false)
	menus_follow(match)
	if !typing {
		for action in sa.slice(&actions) {
			rest := action
			for rest != "" {
				part, _, after := strings.partition(rest, ";")
				command := strings.trim_space(part)
				switch command {
				case "escmenu":
					command_run(match, command)
				case "chat", "teamchat", "cmd", "say", "say_team":
					// Offline training has no chat over the overlay.
					if !ssf3_offline_active(match) do command_run(match, command)
				}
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
// The overlay's geometry, shared by drawing and the clicks

SSF3_Layout :: struct {
	w, h:            f32,
	cx:              f32,
	bg_x, bg_y:      f32, // the whole background image, fitted inside the arena band
	bg_w, bg_h:      f32,
	stage_x0:        f32,
	stage_x1:        f32,
	ground_y:        f32,
	k:               f32, // stage x (0..2000) -> view x
	y_scale:         f32, // stage y (height above the ground) -> view y
	fig_scale:       f32, // world units -> view units for the gostek preview
	fig_h:           f32,
	primary_chips:   [net.SSF3_PRIMARY_COUNT]Ssf3_Box,
	secondary_chips: [net.SSF3_SECONDARY_COUNT]Ssf3_Box,
	join:            Ssf3_Box,
	leave:           Ssf3_Box,
	join_caption:    string, // JOIN CHALLENGER QUEUE, or PRACTICE / STOP PRACTICE for the champion
	join_enabled:    bool,
	join_practice:   bool, // the join slot sends .Practice now
	leave_enabled:   bool,
	picker_enabled:  bool,
	selected_primary:   net.SSF3_Primary_Power,
	selected_secondary: net.SSF3_Secondary_Power,
	role:            online.SSF3_Role,
	queue_index:     int,
	signed_in:       bool,
	actions_open:    bool,
	role_note:       string,
	note_warn:       bool,
	offline:         bool, // local training, without the gather queue
}

ssf3_overlay_layout :: proc(match: ^Match, view_w: f32) -> (l: SSF3_Layout) {
	state := ssf3_state_ptr(match)
	if state == nil do return
	slot := u8(match.me)
	offline := ssf3_offline_active(match)
	signed_in := true if offline else match.line.hello.token.length > 0
	actions_open := true if offline else (!match.line.gather_known || match.line.gather.phase == .Idle)
	l.w, l.h = view_w, ui.VIEW_HEIGHT
	l.cx = view_w / 2
	// Fit the whole supplied picture inside the arena band: no crop, letterboxed only
	// when the view's shape doesn't match its 1926x686 aspect.
	band_h := SSF3_CONTROLS_Y - SSF3_ARENA_TOP
	l.bg_w = min(view_w, band_h * SSF3_BG_ASPECT)
	l.bg_h = l.bg_w / SSF3_BG_ASPECT
	l.bg_x = (view_w - l.bg_w) / 2
	l.bg_y = SSF3_CONTROLS_Y - l.bg_h // bottom-aligned: lowest floor with the whole image shown
	l.stage_x0 = l.bg_x + 8
	l.stage_x1 = l.bg_x + l.bg_w - 8
	l.ground_y = l.bg_y + l.bg_h * SSF3_BG_FEET
	l.k = (l.stage_x1 - l.stage_x0) / SSF3_STAGE_MAX_X
	l.y_scale = (l.ground_y - (SSF3_ARENA_TOP + 4)) / SSF3_STAGE_MAX_Y
	l.fig_scale = SSF3_FIGHTER_SCALE
	l.fig_h = 26 * l.fig_scale
	l.signed_in = signed_in
	l.actions_open = actions_open

	// The controls: two rows of four power chips on the left (primary specials above,
	// secondary powers below), JOIN CHALLENGER QUEUE and LEAVE SSF3 on the right. Offline
	// training picks its powers on the training page and shows a summary instead.
	join_w, leave_w := f32(146), f32(82)
	l.leave = {view_w - SSF3_MARGIN - leave_w, 386, leave_w, 24}
	l.join = {l.leave.x - 6 - join_w, 386, join_w, 24}
	l.offline = offline
	if offline do l.join = {}
	chips_x0 := SSF3_MARGIN
	chips_x1 := (l.leave.x if offline else l.join.x) - 8
	chip_w := (chips_x1 - chips_x0 - SSF3_CHIP_GAP * 3) / 4
	if !offline {
		for i in 0 ..< net.SSF3_PRIMARY_COUNT {
			l.primary_chips[i] = {chips_x0 + f32(i) * (chip_w + SSF3_CHIP_GAP), 385, chip_w, SSF3_CHIP_H - 13}
		}
		for i in 0 ..< net.SSF3_SECONDARY_COUNT {
			l.secondary_chips[i] = {chips_x0 + f32(i) * (chip_w + SSF3_CHIP_GAP), 405, chip_w, SSF3_CHIP_H - 13}
		}
	}

	l.role, l.queue_index = online.ssf3_role_of(state, slot)
	if offline {
		l.selected_primary = online.ssf3_offline_primary_pick()
		l.selected_secondary = online.ssf3_offline_secondary_pick()
	} else {
		l.selected_primary, l.selected_secondary = online.ssf3_selected_powers(state, true, slot)
	}
	l.picker_enabled = online.ssf3_can_select(state, true, slot)
	can_join, join_note := online.ssf3_can_join(state, true, slot, signed_in)
	can_leave, _ := online.ssf3_can_leave(state, true, slot)
	l.join_caption = "JOIN CHALLENGER QUEUE"
	l.join_enabled = actions_open && can_join
	l.leave_enabled = actions_open && can_leave
	if offline {
		l.role = .Champion
		l.picker_enabled = false
		l.join_enabled = false
		l.leave_enabled = true
	}

	// The join slot also holds practice: the waiting champion gets PRACTICE (or STOP
	// PRACTICE while practicing); everyone else keeps JOIN CHALLENGER QUEUE (joining a
	// champion's practice ends it and starts a rated match).
	if state.practice {
		if l.role == .Champion {
			l.join_caption, l.join_practice, l.join_enabled = "STOP PRACTICE", true, actions_open
		}
	} else if l.role == .Champion && state.phase == .Waiting {
		l.join_caption, l.join_practice, l.join_enabled = "PRACTICE", true, actions_open
	}

	if state.practice {
		l.role_note = "PRACTICE · training dummy · no rating"
		if l.role == .None {
			if signed_in && can_join {
				l.role_note = "PRACTICE · training dummy · no rating · join to challenge"
			} else if join_note != "" {
				l.role_note, l.note_warn = join_note, true
			}
		}
	} else {
		switch l.role {
	case .Champion:
		switch state.phase {
		case .Waiting:
			l.role_note = "Champion · waiting for a challenger; you can change powers."
		case .Match_End:
			l.role_note = "Champion · change powers or wait for the next challenger."
		case .Inactive:
			l.role_note = "Champion."
		case .Countdown, .Fighting, .Round_End:
			l.role_note = "Champion · powers locked; leaving forfeits the match (MMR counts)."
			l.note_warn = true
		}
	case .Challenger:
		l.role_note = "Challenger · powers locked; leaving forfeits the match (MMR counts)."
		l.note_warn = true
	case .Queued:
		l.role_note = fmt.tprintf("Queued #%d · you can change powers.", l.queue_index + 1)
	case .None:
		if signed_in && can_join {
			l.role_note = "Spectating · join the challenger queue to fight the champion."
		} else {
			l.role_note = "Spectating."
			if join_note != "" {
				l.role_note = join_note
				l.note_warn = true
			}
		}
		}
	}
	if offline {
		l.role_note = "OFFLINE TRAINING · training dummy · no rating"
	} else if !actions_open {
		l.role_note = "SSF3 closes when a gather starts."
		l.note_warn = true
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
		slot = state.champion.slot, character = state.champion.fighter, x = 500, y = 0,
		primary_power = state.champion.primary_power,
		secondary_power = state.champion.secondary_power,
		facing_left = false, health = 100, state = .Idle,
	}
	frame.fighters[1] = {
		slot = state.challenger.slot, character = state.challenger.fighter, x = 1500, y = 0,
		primary_power = state.challenger.primary_power,
		secondary_power = state.challenger.secondary_power,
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
	if state.practice do return "Training Dummy"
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

// A frame fighter's loadout as a short label ("Hadouken / Shoryuken").
ssf3_frame_power_text :: proc(f: ^net.SSF3_Fighter_Frame) -> string {
	primary := online.ssf3_primary_power_info(f.primary_power)
	secondary := online.ssf3_secondary_power_info(f.secondary_power)
	return fmt.tprintf("%s / %s", primary.name, secondary.name)
}

// Which frame side holds `slot` (0 or 1); 0 when neither does.
ssf3_frame_side_for_slot :: proc(frame: ^net.Msg_SSF3_Frame, slot: u8) -> int {
	if frame.fighters[1].slot == slot do return 1
	return 0
}

ssf3_side_rounds :: proc(state: ^net.Msg_SSF3_State, f: ^net.SSF3_Fighter_Frame) -> u8 {
	return state.champion_rounds if ssf3_side_is_champion(state, f) else state.challenger_rounds
}

@(private = "file")
ssf3_inside :: proc(point: [2]f32, x, y, w, h: f32) -> bool {
	return point.x >= x && point.x < x + w && point.y >= y && point.y < y + h
}

// ---------------------------------------------------------------------------------
// Clicks on the overlay: the power pickers and the join/leave buttons

ssf3_panel_input :: proc(match: ^Match) {
	if !ssf3_overlay_active(match) do return
	if match.settings || hud.menus_any_open(&match.hud.menus) do return
	if !rl.IsMouseButtonPressed(.LEFT) || match.input.clicked do return
	point := match.input.cursor
	l := ssf3_overlay_layout(match, match.camera.view.x)
	if !l.offline {
		for i in 0 ..< net.SSF3_PRIMARY_COUNT {
			b := l.primary_chips[i]
			if ssf3_inside(point, b.x, b.y, b.w, b.h) {
				match.input.clicked = true
				if l.picker_enabled do ssf3_pick_primary(match, net.SSF3_Primary_Power(i))
				return
			}
		}
		for i in 0 ..< net.SSF3_SECONDARY_COUNT {
			b := l.secondary_chips[i]
			if ssf3_inside(point, b.x, b.y, b.w, b.h) {
				match.input.clicked = true
				if l.picker_enabled do ssf3_pick_secondary(match, net.SSF3_Secondary_Power(i))
				return
			}
		}
	}
	if l.join_enabled && ssf3_inside(point, l.join.x, l.join.y, l.join.w, l.join.h) {
		match.input.clicked = true
		if l.join_practice {
			ssf3_practice_toggle(match)
		} else {
			ssf3_join(match)
		}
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
	case .Roll:
		// `timer` is the roll's ticks left (18 at the start): the tumble plays through.
		return .Roll, i32(1 + clamp(18 - int(f.timer), 0, 18))
	case .Cannon:
		// Airborne tumble: a fast roll cycle, the caller adds the flip's spin.
		return .Cannon, i32(1 + int(seconds * 44) % 20)
	case .Prone:
		// Soldat's prone pose: lying/crawling, or the superman glide with the jet firing.
		return .Prone, i32(26)
	case .Attack:
		if f.attack == .Secondary {
			switch ssf3_secondary_style(f) {
			case .Ryu, .Dhalsim:
				return .Attack_Heavy, i32(1 + clamp(int(f.timer), 0, 20))
			case .Ken:
				return .Attack_Light, i32(1 + clamp(int(f.timer), 0, 17))
			case .Blanka:
				// Rolling Attack: Blanka's own tumble, spun by the draw
				return .Roll, i32(1 + int(seconds * 44) % 20)
			}
		}
		heavy := f.attack == .Heavy || f.attack == .Kick || (f.attack == .Special && (ssf3_primary_style(f) == .Ken || ssf3_primary_style(f) == .Blanka))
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

// The SSF3 attack animation: the body/leg POA pose and its frames, plus whether the legs
// animation is replaced (the kick uses its own leg animation so the foot actually kicks
// instead of a punch body playing). The frame follows the attack timer across its
// startup/active/recovery so the pose reaches its hit pose on the active ticks.
ssf3_attack_pose :: proc(ff: ^net.SSF3_Fighter_Frame) -> (body: res.Animation_Id, total: int, legs: res.Animation_Id, override_legs: bool) {
	body = .SSF3_Guard
	total = 20
	legs = .Stand
	#partial switch ff.attack {
	case .Light:
		body, total = .SSF3_Jab, 15
	case .Heavy:
		body, total = .SSF3_Hook, 26
	case .Kick:
		body, total, legs, override_legs = .SSF3_Guard, 22, .SSF3_Kick, true
	case .Special:
		switch ff.primary_power {
		case .Hadouken:         body, total = .SSF3_Cast, 28
		case .Shoryuken:        body, total = .SSF3_Upper, 29
		case .Electric_Thunder: body, total = .SSF3_Electric, 29
		case .Yoga_Fire:        body, total = .SSF3_Flame, 31
		}
	case .Secondary:
		switch ff.secondary_power {
		case .Shoryuken:      body, total = .SSF3_Upper, 31
		case .Hadouken:       body, total = .SSF3_Cast, 25
		case .Rolling_Attack: body, total = .Roll, 24
		case .Yoga_Flame:     body, total = .SSF3_Flame, 32
		}
	case .None:
	}
	return
}

@(private = "file")
ssf3_attack_frame :: proc(animations: ^res.Animations, id: res.Animation_Id, timer, total: int) -> i32 {
	if animations == nil do return 1
	count := int(animations[id].frame_count)
	if count <= 1 do return 1
	t := clamp(f32(timer) / f32(max(total - 1, 1)), 0, 1)
	return i32(1 + int(t * f32(count - 1)))
}

@(private = "file")
ssf3_projectile_color :: proc(kind: u8) -> rl.Color {
	switch kind {
	case 0: return {120, 180, 255, 255} // Ryu's primary Hadouken
	case 1: return {255, 120, 78, 255} // Ken's secondary Hadouken
	case 2: return {112, 224, 128, 255}
	case 3: return {240, 200, 84, 255} // Dhalsim's primary Yoga Fire
	}
	return {236, 239, 244, 255}
}

// A Soldat spark sprite at UI `x,y` (units), drawn in the overlay's pixel space. The
// sprites are loaded with the fighting screen; a mod without them falls back to a small
// flat ember so an effect never disappears entirely.
@(private = "file")
ssf3_sprite :: proc(match: ^Match, u: ^ui.Ui, kind: draw.Ssf3_Sprite, x, y, size: f32, angle: f32, color: rl.Color) {
	if !match.ssf3_art_loaded || len(match.ssf3_art.book.atlas.pages) == 0 {
		// A mod without the Soldat spark images still shows a small coloured ember rather
		// than losing the effect entirely.
		ui.rrect(u, x - size * 0.32, y - size * 0.32, size * 0.64, size * 0.64, size * 0.2, color)
		return
	}
	// match_draw already translated by the view's origin; use the view-local pixel space.
	at := [2]f32{x * u.scale, y * u.scale}
	rl.BeginBlendMode(.ALPHA_PREMULTIPLY)
	draw.ssf3_draw_kind_px(&match.ssf3_art, kind, at, size * u.scale, angle, {color.r, color.g, color.b, color.a})
	rl.EndBlendMode()
}

@(private = "file")
ssf3_explosion :: proc(match: ^Match, u: ^ui.Ui, frame: int, x, y, size: f32, angle: f32, color: rl.Color) {
	if !match.ssf3_art_loaded || len(match.ssf3_art.book.atlas.pages) == 0 do return
	at := [2]f32{x * u.scale, y * u.scale}
	rl.BeginBlendMode(.ALPHA_PREMULTIPLY)
	draw.ssf3_draw_explosion_px(&match.ssf3_art, frame, at, size * u.scale, angle, {color.r, color.g, color.b, color.a})
	rl.EndBlendMode()
}

// A few drifting embers/sparks around a point: Soldat's own fire/spark sprites.
// A stable per-effect angle in radians; seeded by position/tick so the pixel flames
// flicker without a global RNG.
@(private = "file")
frand_angle :: proc(x, seconds: f32, i: int) -> f32 {
	return math.sin(x * 0.37 + seconds * 9.0 + f32(i) * 1.7) * 2.2
}

@(private = "file")
ssf3_embers :: proc(match: ^Match, u: ^ui.Ui, x, y, radius, size: f32, seconds: f32, color: rl.Color, count := 5, kind := draw.Ssf3_Sprite.Fire) {
	for k in 0 ..< count {
		a := seconds * 7 + f32(k) * (2 * math.PI / f32(count))
		r := radius * (0.55 + 0.45 * abs(math.sin(seconds * 13 + f32(k) * 1.7)))
		px := x + math.cos(a) * r
		py := y + math.sin(a * 1.3) * r * 0.75
		ssf3_sprite(match, u, kind, px, py, size * (0.55 + 0.35 * abs(math.sin(seconds * 19 + f32(k)))), a + seconds * 5, color)
	}
}

// The U power's cooldown chip under a fighter's health bar: POWER, READY or the seconds
// left (from `secondary_cd`), and a bar filling as it comes back.
@(private = "file")
ssf3_draw_power :: proc(u: ^ui.Ui, x, y, w, h: f32, cd: u16) {
	ready := online.ssf3_secondary_ready(cd)
	border := SSF3_YELLOW if ready else SSF3_PANEL_LINE
	ui.box(u, x, y, w, h, {16, 8, 40, 232}, border)
	ui.write(u, ui.TINY, "POWER", {x + 6, y + 2}, SSF3_POWER_READY if ready else SSF3_MUTED)
	ssf3_text_right(u, ui.TINY, online.ssf3_secondary_text(cd), x + w - 6, y + 2, SSF3_POWER_READY if ready else SSF3_MUTED)
	bar_x, bar_y, bar_w, bar_h := x + 5, y + 15, w - 10, f32(3)
	ui.rrect(u, bar_x, bar_y, bar_w, bar_h, 1.5, {58, 34, 92, 255})
	fill := online.ssf3_secondary_fill(cd)
	if fill > 0 do ui.rrect(u, bar_x, bar_y, bar_w * fill, bar_h, 1.5, SSF3_POWER_READY if ready else SSF3_POWER_CHARGING)
}

@(private = "file")
ssf3_draw_hp_bar :: proc(u: ^ui.Ui, x, y, w, h: f32, health: int, reverse: bool) {
	pct := clamp(f32(health) / 100.0, 0, 1)
	ui.box(u, x, y, w, h, SSF3_HP_BG, SSF3_PANEL_LINE)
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
	fill, border, text := SSF3_PANEL, SSF3_PANEL_LINE, SSF3_TEXT
	if !enabled {
		fill, border, text = {20, 12, 38, 200}, {90, 70, 140, 100}, SSF3_FAINT
	} else if primary {
		fill, border = SSF3_MAGENTA_HOT if hovered else SSF3_MAGENTA, SSF3_YELLOW
	} else if hovered {
		fill, border = SSF3_PANEL_HOT, SSF3_CYAN
	}
	ui.box(u, b.x, b.y, b.w, b.h, fill, border)
	ssf3_text_mid(u, ui.BOLD, label, b.x + b.w / 2, b.y + (b.h - ui.height_of(u, ui.BOLD)) / 2, SSF3_TEXT if primary else text)
}

// One tongue of the jet's exhaust: a flame pointing along `dx, dy` (unit-ish), wide at
// the nozzle and fading to nothing at the tip, flickering; the caller layers the glow and
// the second tongue. Sizes are view units.
@(private = "file")
ssf3_jet_flame :: proc(u: ^ui.Ui, x, y, dx, dy, length, width: f32, seconds: f32, seed: f32, dir: f32) {
	flick := 0.80 + 0.20 * abs(math.sin(seconds * 38 + seed))
	l := length * flick
	px, py := -dy, dx // across the flame
	// outer: orange, fading at the tip
	ui.quad(u,
		{{x + px * width, y + py * width}, {x - px * width, y - py * width},
		 {x + dx * l - px * width * 0.28, y + dy * l - py * width * 0.28}, {x + dx * l + px * width * 0.28, y + dy * l + py * width * 0.28}},
		{{255, 190, 96, 225}, {255, 148, 58, 225}, {255, 92, 34, 0}, {255, 108, 42, 0}})
	// inner: the hot white-yellow core, shorter
	li := l * 0.56
	wi := width * 0.52
	ui.quad(u,
		{{x + px * wi, y + py * wi}, {x - px * wi, y - py * wi},
		 {x + dx * li - px * wi * 0.2, y + dy * li - py * wi * 0.2}, {x + dx * li + px * wi * 0.2, y + dy * li + py * wi * 0.2}},
		{{255, 248, 220, 245}, {255, 218, 148, 235}, {255, 188, 96, 0}, {255, 166, 68, 0}})
	// a couple of sparks thrown back along the exhaust
	for k in 0 ..< 2 {
		t := f32(k + 1) * 0.5
		sx_ := x + dx * l * (0.8 + t * 0.7) + px * width * (0.7 - t) * dir
		sy_ := y + dy * l * (0.8 + t * 0.7) + py * width * (0.7 - t) * dir
		ui.circle(u, sx_, sy_, 1.8 - t * 0.6, {255, 214, 140, u8(190 - t * 90)})
	}
}

// One fighter on the stage: shadow and trails, the gostek in its pose, the hit or block
// reaction and the U power's effect. The server
// owns positions; the lunge, lift and spin are only the animation.
@(private = "file")
ssf3_primary_style :: proc(ff: ^net.SSF3_Fighter_Frame) -> net.SSF3_Fighter {
	return online.ssf3_primary_power_character(ff.primary_power)
}

@(private = "file")
ssf3_secondary_style :: proc(ff: ^net.SSF3_Fighter_Frame) -> net.SSF3_Fighter {
	return online.ssf3_secondary_power_character(ff.secondary_power)
}

@(private = "file")
ssf3_draw_fighter :: proc(match: ^Match, u: ^ui.Ui, l: ^SSF3_Layout, ff: ^net.SSF3_Fighter_Frame, seconds: f32) {
	dir := f32(-1) if ff.facing_left else f32(1)
	lunge, lift, spin := f32(0), f32(0), f32(0)
	secondary := ff.state == .Attack && ff.attack == .Secondary
	if ff.state == .Attack {
		switch ff.attack {
		case .Light:   lunge = 7
		case .Heavy:   lunge = 14
		case .Kick:    lunge = 10
		case .Special: lunge = 12
		case .Secondary:
			switch ssf3_secondary_style(ff) {
			case .Ryu:
				lunge = 4
				lift = -min(f32(ff.timer), 8) * 2.4 // the uppercut's small rise, as animation
			case .Ken:     lunge = 8
			case .Blanka:  lunge, spin = 16, dir * (1 + seconds * 22)
			case .Dhalsim: lunge = 6
			}
		case .None:
		}
		// The attack keeps the gostek's actual position: while rolling, prone or
		// airborne, do not add the standing lunge/lift that would detach it from the hitbox.
		legs_now := res.Animation_Id(ff.legs)
		moving_pose := ff.y > 1.0 || ff.state == .Cannon ||
			legs_now == .Roll || legs_now == .Roll_Back || legs_now == .Prone ||
			legs_now == .Prone_Move || legs_now == .Get_Up
		if moving_pose {
			lunge = 0
			lift = 0
		}
	} else if ff.state == .Roll {
		lunge = 4
	} else if ff.state == .Cannon {
		spin = dir * (1.2 + seconds * 20) // the cannonball's air flip
	} else if ff.state == .Prone {
		// prone/crawl/superman: the server's x/y, the low prone pose
	} else if ff.state == .Hit || ff.hitstun > 0 {
		lunge = -6
	}
	sx := l.stage_x0 + clamp(ff.x, 0, SSF3_STAGE_MAX_X) * l.k + dir * lunge
	sy := l.ground_y - clamp(ff.y, 0, SSF3_STAGE_MAX_Y) * l.y_scale + lift

	// Shadow, smaller and fainter as it leaves the ground.
	air := clamp(clamp(ff.y, 0, SSF3_STAGE_MAX_Y) / 460, 0, 1)
	sh := 1 - air * 0.65
	ui.rrect(u, sx - 24 * sh, l.ground_y - 4, 48 * sh, 8, 4, {0, 0, 0, u8(120 * sh)})

	hit := ff.state == .Hit || ff.hitstun > 0
	guard := ff.state == .Block || ff.blocking
	jetting := ff.jetting

	// Soldat's movement: the roll's low speed lines and dust, the superman glide's own
	// streaks, and the jet's flames while the jet is firing.
	if ff.state == .Roll {
		for i in 0 ..< 3 {
			yy := sy - 12 - f32(i) * 9
			xi := sx - dir * (28 + f32(i) * 14) - 20
			ui.rrect(u, xi, yy, 20, 2, 1, {214, 232, 255, u8(96 - i * 26)})
		}
		ui.rrect(u, sx - dir * 34 - 8, l.ground_y - 7, 16, 6, 3, {210, 206, 200, 80})
	} else if ff.state == .Cannon {
		for i in 0 ..< 4 {
			yy := sy - l.fig_h * 0.52 + f32(i - 1) * 5
			xi := sx - dir * (22 + f32(i) * 12)
			ui.line(u, {xi, yy}, {xi - dir * 16, yy}, 2.6, {196, 224, 255, u8(124 - i * 28)})
		}
		ui.glow(u, sx - dir * 12, sy - l.fig_h * 0.5, 38, {150, 200, 255, 74})
	} else if ff.state == .Prone && jetting {
		// the superman glide: flat speed lines trailing behind the prone body
		for i in 0 ..< 3 {
			yy := sy - 10 - f32(i) * 7
			xi := sx - dir * (34 + f32(i) * 15)
			ui.line(u, {xi, yy}, {xi - dir * 20, yy}, 2.4, {214, 232, 255, u8(112 - i * 28)})
		}
	}
	if jetting {
		// The jet's exhaust under the feet (standing/jumping), or behind the fighter while
		// rolling, tumbling or gliding. No fuel gauge: the jet is only a held trigger.
		jx, jy := sx - dir * 2, sy - 4
		dx, dy, jl, jw: f32 = -dir * 0.24, 0.97, 20, 7
		switch ff.state {
		case .Roll:
			jx, jy = sx - dir * 16, sy - 10
			dx, dy, jl = -dir * 0.85, 0.55, 24
		case .Cannon:
			jx, jy = sx - dir * 10, sy - l.fig_h * 0.46
			dx, dy, jl = -dir * 0.72, 0.42, 28
		case .Prone:
			jx, jy = sx - dir * 26, sy - 12
			dx, dy, jl = -dir * 0.94, 0.34, 30
		case .Jump:
			jx, jy = sx - dir * 3, sy - 6
			dx, dy, jl = -dir * 0.22, 0.97, 22
		case .Idle, .Walk, .Crouch, .Attack, .Block, .Hit, .KO:
			jx, jy = sx - dir * 2, sy - 4
			dx, dy, jl = -dir * 0.24, 0.97, 18
		}
		length := math.sqrt_f32(dx * dx + dy * dy)
		if length > 0 {
			dx /= length
			dy /= length
		}
		ui.glow(u, jx, jy, 36, {255, 158, 72, 116})
		ssf3_jet_flame(u, jx + jy * 5, jy - jx * 5, dx - 0.14 * dir, dy + 0.1, jl * 0.72, jw * 0.6, seconds, 1.9, -1)
		ssf3_jet_flame(u, jx - jy * 5, jy + jx * 5, dx + 0.14 * dir, dy + 0.1, jl * 0.72, jw * 0.6, seconds, 4.2, 1)
		ssf3_jet_flame(u, jx, jy, dx, dy, jl, jw, seconds, 0.6, 1)
	}

	if hit {
		ui.glow(u, sx, sy - l.fig_h * 0.5, 44, {255, 96, 64, 105})
	} else if guard {
		ui.glow(u, sx + dir * 16, sy - l.fig_h * 0.55, 36, {88, 162, 255, 95})
	}

	// Hit, block, KO and the cannonball's air tumble use the fighting poses; movement,
	// jumps, rolls, prone and jet animations come straight from the server's core Soldier.
	// A punch/power while moving uses the core legs animation plus its attack body, so the
	// attack stays on the gostek's real position; rolling/prone keep their whole pose and
	// get a small hand flash instead.
	use_fight_pose := false
	pose: draw.Fighter_Pose
	frame: i32
	#partial switch ff.state {
	case .Hit, .Block, .KO, .Cannon:
		pose, frame = ssf3_pose_of(ff, seconds)
		use_fight_pose = true
	}
	attack_on_movement := false
	if match.honour_previewed && match.honour_preview.animations != nil {
		at := [2]f32{u.origin.x + sx * u.scale, u.origin.y + sy * u.scale}
		rlgl.PushMatrix()
		airborne := ff.y > 0.5 || ff.state == .Cannon || (ff.state == .Prone && (jetting || ff.y > 4))
		if use_fight_pose {
			draw.draw_fighter_preview(&match.honour_preview, ssf3_dress(match, ff.slot), at, l.fig_scale * u.scale, ff.facing_left, pose, frame, spin, airborne)
		} else {
			legs_id := res.Animation_Id(ff.legs)
			core_legs := legs_id
			body_id := res.Animation_Id(ff.body)
			if int(legs_id) >= int(res.Animation_Id.SSF3_Kick) do legs_id = .Stand
			if int(body_id) >= int(res.Animation_Id.SSF3_Kick) do body_id = .Stand
			lf := i32(max(ff.legs_frame, 1))
			bf := i32(max(ff.body_frame, 1))
			if ff.state == .Attack {
				attack_body, attack_total, kick_legs, kick_legs_override := ssf3_attack_pose(ff)
				body_id = attack_body
				if attack_body == .Roll {
					bf = i32(1 + int(seconds * 44) % 20)
				} else {
					bf = ssf3_attack_frame(match.honour_preview.animations, attack_body, int(ff.timer), attack_total)
				}
				if kick_legs_override {
					legs_id, lf = kick_legs, ssf3_attack_frame(match.honour_preview.animations, kick_legs, int(ff.timer), attack_total)
				}
				if core_legs == .Roll || core_legs == .Roll_Back || core_legs == .Prone ||
					core_legs == .Prone_Move || core_legs == .Get_Up {
					body_id = res.Animation_Id(ff.body)
					if int(body_id) >= int(res.Animation_Id.SSF3_Kick) do body_id = .Stand
					legs_id = core_legs
					lf = i32(max(ff.legs_frame, 1))
					attack_on_movement = true
				}
			}
			draw.draw_fighter_soldat(&match.honour_preview, ssf3_dress(match, ff.slot), at, l.fig_scale * u.scale, ff.facing_left, legs_id, lf, body_id, bf, spin, airborne)
		}
		rlgl.PopMatrix()
		rlgl.DisableBackfaceCulling() // the overlay's shapes are wound either way
	}
	if attack_on_movement {
		hx := sx + dir * 16
		hy := sy - l.fig_h * 0.46
		ui.glow(u, hx, hy, 24, {255, 220, 160, 80})
		ui.line(u, {hx - dir * 4, hy - 9}, {hx + dir * 10, hy - 1}, 2.2, {255, 240, 200, 160})
	}

	if hit {
		// Soldat's little blood/spark sprites burst on the body while hitstun lasts.
		flash := f32(0.55 + 0.45 * abs(math.sin(rl.GetTime() * 26)))
		cy := sy - l.fig_h * 0.55
		for k in 0 ..< 3 {
			a := f32(rl.GetTime()) * 10 + f32(k) * 2.1
			ssf3_sprite(match, u, .Blood, sx + math.cos(a) * (10 + f32(k) * 5), cy + math.sin(a) * 12, 26 + f32(k) * 5, a, {255, 255, 255, u8(210 * flash)})
		}
		ssf3_sprite(match, u, .Spark, sx - dir * 8, cy - 6, 30, -dir * 0.5, {255, 226, 188, u8(230 * flash)})
	} else if guard {
		fx := sx + dir * 22
		for k in 0 ..< 3 {
			yy := sy - l.fig_h * 0.78 + f32(k) * l.fig_h * 0.2
			ssf3_sprite(match, u, .Spark, fx, yy, 24 + f32(k) * 3, seconds * 2 + f32(k), {150, 210, 255, 210})
		}
	}

	// The U power, per loadout: Shoryuken's rising flame, Hadouken's charge (its orb is
	// a projectile in the frame), Rolling Attack's electric spin, Yoga Flame's short cone.
	// All of it is the mod's Soldat spark sprites (lilfire, plomyk, spawnspark), not flat
	// neon boxes.
	if secondary {
		switch ssf3_secondary_style(ff) {
		case .Ryu:
			fx := sx + dir * 20
			cy := sy - l.fig_h * 0.68
			ui.glow(u, fx, cy, 44, {255, 160, 60, 105})
			for k in 0 ..< 4 {
				yy := sy - l.fig_h * 0.25 - f32(k) * l.fig_h * 0.22
				ssf3_sprite(match, u, .Flame, fx + dir * f32(k) * 2, yy, 40 - f32(k) * 4, seconds * 8 + f32(k), {255, 196 + u8(k * 12), 110, 235})
			}
			ssf3_embers(match, u, fx, cy, 26, 22, seconds, {255, 220, 150, 220}, 4)
		case .Ken:
			charge := clamp(1 - f32(ff.timer) / 10, 0, 1)
			if charge > 0 {
				fx := sx + dir * 26
				cy := sy - l.fig_h * 0.5
				ui.glow(u, fx, cy, 24 + 12 * charge, {255, 130, 80, u8(120 * charge)})
				ssf3_sprite(match, u, .Fire, fx, cy, 22 + 18 * charge, seconds * 7, {255, 170, 100, u8(235 * charge)})
				ssf3_sprite(match, u, .Flame, fx, cy, 18 + 12 * charge, -seconds * 5, {255, 232, 190, u8(230 * charge)})
			}
		case .Blanka:
			cy := sy - l.fig_h * 0.48
			ui.glow(u, sx, cy, 50, {112, 224, 128, 100})
			for k in 0 ..< 7 {
				a := seconds * 14 + f32(k) * (2 * math.PI / 7)
				bx := sx + math.cos(a) * (27 + 5 * math.sin(seconds * 30 + f32(k)))
				by := cy + math.sin(a) * (23 + 5 * math.cos(seconds * 24 + f32(k)))
				ssf3_sprite(match, u, .Spark, bx, by, 26 + 6 * abs(math.sin(seconds * 21 + f32(k))), a, {180, 255, 190, 235})
			}
			ssf3_embers(match, u, sx, cy, 30, 18, seconds, {224, 255, 224, 220}, 4, .Spark)
		case .Dhalsim:
			cy := sy - l.fig_h * 0.55
			x0 := sx + dir * 14
			ln := f32(72)
			pulse := f32(0.85 + 0.15 * abs(math.sin(seconds * 26)))
			for k in 0 ..< 5 {
				t := f32(k) / 4
				px := x0 + dir * ln * t
				py := cy - 4 + math.sin(seconds * 24 + f32(k)) * 5
				size := (34 + 26 * t) * pulse
				ssf3_sprite(match, u, .Flame, px, py, size, (seconds * 9 + f32(k) * 1.2) * -dir, {255, u8(140 + 30 * t), 50, u8(220 - 25 * k)})
				ssf3_sprite(match, u, .Fire, px, py, size * 0.62, seconds * 12 + f32(k), {255, 236, 160, u8(225 - 25 * k)})
			}
			ui.glow(u, x0 + dir * ln * 0.4, cy, 36, {255, 140, 50, 95})
			ssf3_embers(match, u, x0 + dir * ln * 0.5, cy, 32, 18, seconds, {255, 190, 90, 220}, 4)
		}
	} else if ff.state == .Attack && ff.attack == .Special {
		// Melee primary powers have no projectile; they get the same Soldat spark effect
		// as their chosen power: Shoryuken's rising flame and Electric Thunder's sparks.
		#partial switch ssf3_primary_style(ff) {
		case .Ken:
			fx := sx + dir * 18
			cy := sy - l.fig_h * 0.66
			pulse := f32(0.8 + 0.2 * abs(math.sin(seconds * 28)))
			ui.glow(u, fx, cy, 40, {255, 150, 70, 110})
			for k in 0 ..< 4 {
				yy := sy - l.fig_h * 0.28 - f32(k) * l.fig_h * 0.2
				ssf3_sprite(match, u, .Flame, fx + dir * f32(k) * 2, yy, (38 - f32(k) * 4) * pulse, seconds * 8 + f32(k), {255, 200, 120, 235})
			}
			ssf3_embers(match, u, fx, cy, 26, 20, seconds, {255, 226, 170, 220}, 4)
		case .Blanka:
			cy := sy - l.fig_h * 0.48
			ui.glow(u, sx, cy, 48, {112, 224, 128, 100})
			for k in 0 ..< 7 {
				a := seconds * 14 + f32(k) * (2 * math.PI / 7)
				bx := sx + math.cos(a) * (25 + 5 * math.sin(seconds * 30 + f32(k)))
				by := cy + math.sin(a) * (22 + 5 * math.cos(seconds * 24 + f32(k)))
				ssf3_sprite(match, u, .Spark, bx, by, 24 + 6 * abs(math.sin(seconds * 21 + f32(k))), a, {180, 255, 190, 235})
			}
			ssf3_embers(match, u, sx, cy, 28, 18, seconds, {224, 255, 224, 220}, 4, .Spark)
		}
	}


}

@(private = "file")
ssf3_draw_top :: proc(u: ^ui.Ui, l: ^SSF3_Layout, state: ^net.Msg_SSF3_State, frame: ^net.Msg_SSF3_Frame, timer: u16) {
	view_w := l.w
	cx := l.cx
	ui.box(u, 0, 0, view_w, 25, {12, 5, 32, 238}, SSF3_PANEL_LINE)
	ui.write(u, SSF3_TITLE, "SSF3", {SSF3_MARGIN, 3}, SSF3_YELLOW)
	title_w := ui.width_of(u, SSF3_TITLE, "SSF3")
	subtitle := "1v1 FIGHTING · PRACTICE" if state.practice else "1v1 FIGHTING · WAITING ROOM"
	ui.write(u, ui.TINY, subtitle, {SSF3_MARGIN + title_w + 10, 11}, SSF3_MUTED)

	phase := "PRACTICE  ·  NO RATING" if state.practice else online.ssf3_phase_text(state.phase)
	if !state.practice && (state.phase == .Countdown || state.phase == .Fighting || state.phase == .Round_End) {
		phase = fmt.tprintf("ROUND %d / 3  ·  %s", state.round, phase)
	}
	ssf3_text_right(u, ui.BOLD, phase, view_w - SSF3_MARGIN, 8, SSF3_CYAN)

	show_bars := state.practice || (state.phase != .Waiting && state.phase != .Inactive)
	left_x1 := cx - 40
	right_x0 := cx + 40
	if show_bars {
		ssf3_draw_hp_bar(u, SSF3_MARGIN, 27, left_x1 - SSF3_MARGIN, 14, int(frame.fighters[0].health), false)
		ssf3_draw_hp_bar(u, right_x0, 27, view_w - SSF3_MARGIN - right_x0, 14, int(frame.fighters[1].health), true)
		box_w := f32(88) if state.practice else f32(68)
		ui.box(u, cx - box_w / 2, 22, box_w, 46, SSF3_PANEL, SSF3_MAGENTA)
		big, small: string
		if state.practice {
			// Practice: the clock stays full and there is no round end; the top says so.
			big, small = "PRACTICE", "NO RATING"
		} else {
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
		}
		big_col := SSF3_YELLOW if state.phase == .Countdown || state.phase == .Round_End else SSF3_TEXT
		if state.practice {
			ssf3_text_mid(u, ui.BOLD, big, cx, 31, SSF3_YELLOW)
			ssf3_text_mid(u, ui.TINY, small, cx, 52, SSF3_MUTED)
		} else {
			ssf3_text_mid(u, SSF3_TIMER, big, cx, 25, big_col)
			ssf3_text_mid(u, ui.TINY, small, cx, 54, SSF3_MUTED)
		}
	} else {
		ssf3_text_mid(u, SSF3_NAME, "VS", cx, 40, SSF3_MAGENTA)
	}

	// Round pips and role at the outer ends, the U power's cooldown at the inner ends.
	for side in 0 ..< 2 {
		f := &frame.fighters[side]
		champ := ssf3_side_is_champion(state, f)
		rounds := ssf3_side_rounds(state, f)
		pip_y := f32(52)
		for p in 0 ..< 2 {
			on := int(rounds) > p
			px := SSF3_MARGIN + f32(p) * 11 if side == 0 else view_w - SSF3_MARGIN - 8 - f32(1 - p) * 11
			ui.rrect(u, px, pip_y, 8, 8, 2, SSF3_PIP_ON if on else SSF3_PIP_OFF)
		}
		role := "CHAMPION" if champ else "CHALLENGER"
		if state.practice && !champ do role = "TRAINING DUMMY"
		else if l.offline do role = "YOU"
		role_col := SSF3_YELLOW if champ else SSF3_MUTED
		if side == 0 {
			ui.write(u, ui.TINY, role, {SSF3_MARGIN + 28, pip_y - 1}, role_col)
			ssf3_draw_power(u, left_x1 - SSF3_POWER_W, 47, SSF3_POWER_W, SSF3_POWER_H, f.secondary_cd)
		} else {
			ssf3_text_right(u, ui.TINY, role, view_w - SSF3_MARGIN - 28, pip_y - 1, role_col)
			ssf3_draw_power(u, right_x0, 47, SSF3_POWER_W, SSF3_POWER_H, f.secondary_cd)
		}

		// Names: the player, then their chosen power loadout (no named characters).
		name := ssf3_side_name(state, f)
		waiting_slot := side == 1 && state.phase == .Waiting && !state.practice
		if waiting_slot do name = "Waiting for a challenger"
		avail := (cx - 40) - SSF3_MARGIN
		if waiting_slot {
			if side == 0 {
				ui.write(u, SSF3_NAME, ssf3_fit(u, SSF3_NAME, name, avail), {SSF3_MARGIN, 68}, SSF3_TEXT)
			} else {
				ssf3_text_right(u, SSF3_NAME, ssf3_fit(u, SSF3_NAME, name, avail), view_w - SSF3_MARGIN, 68, SSF3_MUTED)
			}
			continue
		}
		tag := fmt.tprintf(" · %s", ssf3_frame_power_text(f))
		tag_budget := max(avail - 90, 0)
		if ui.width_of(u, SSF3_NAME, tag) > tag_budget do tag = ssf3_fit(u, SSF3_NAME, tag, tag_budget)
		tag_w := ui.width_of(u, SSF3_NAME, tag)
		name_fit := ssf3_fit(u, SSF3_NAME, name, avail - tag_w)
		nw := ui.width_of(u, SSF3_NAME, name_fit)
		if side == 0 {
			ui.write(u, SSF3_NAME, name_fit, {SSF3_MARGIN, 68}, SSF3_TEXT)
			ui.write(u, SSF3_NAME, tag, {SSF3_MARGIN + nw, 68}, SSF3_CYAN)
		} else {
			right := view_w - SSF3_MARGIN
			ui.write(u, SSF3_NAME, name_fit, {right - tag_w - nw, 68}, SSF3_TEXT)
			ui.write(u, SSF3_NAME, tag, {right - tag_w, 68}, SSF3_CYAN)
		}
	}

	// The challenger queue on the left, what I am in SSF3 (and any warning) on the right.
	avail := view_w - 2 * SSF3_MARGIN
	qtxt := "" if l.offline else ssf3_fit(u, ui.TINY, online.ssf3_queue_text(state), avail * 0.42)
	qw := ui.width_of(u, ui.TINY, qtxt)
	if qtxt != "" do ui.write(u, ui.TINY, qtxt, {SSF3_MARGIN, 84}, SSF3_MAGENTA_HOT if state.queue_count > 0 else SSF3_MUTED)
	scol := SSF3_CYAN if l.role != .None else SSF3_MUTED
	if l.note_warn do scol = SSF3_YELLOW
	ssf3_text_right(u, ui.TINY, ssf3_fit(u, ui.TINY, l.role_note, avail - qw - 14), view_w - SSF3_MARGIN, 84, scol)
	ui.rule(u, SSF3_MARGIN, view_w - SSF3_MARGIN, 96, SSF3_PANEL_LINE)
}

@(private = "file")
ssf3_draw_stage :: proc(match: ^Match, u: ^ui.Ui, l: ^SSF3_Layout, state: ^net.Msg_SSF3_State, frame: ^net.Msg_SSF3_Frame, timer: u16, seconds: f32) {
	view_w := l.w
	cx := l.cx
	if !match.honour_previewed {
		draw.preview_load(&match.honour_preview, match.mod)
		match.honour_previewed = true
	}
	if !match.ssf3_art_loaded {
		draw.ssf3_art_load(&match.ssf3_art, match.mod)
		match.ssf3_art_loaded = true
	}

	if state.phase == .Waiting && !state.practice {
		if state.champion.slot != net.SSF3_NO_SLOT {
			champ := net.SSF3_Fighter_Frame{
				slot        = state.champion.slot,
				character   = state.champion.fighter,
				x           = 500,
				y           = 0,
				facing_left = false,
				health      = 100,
				state       = .Idle,
			}
			ssf3_draw_fighter(match, u, l, &champ, seconds)
		}
		// the challenger's empty place on the other side of the wide stage
		px := l.stage_x0 + 1500 * l.k
		ui.box(u, px - 26, l.ground_y - l.fig_h, 52, l.fig_h, {16, 15, 26, 170}, {255, 255, 255, 30})
		ssf3_text_mid(u, SSF3_BIG, "?", px, l.ground_y - l.fig_h * 0.74, {255, 255, 255, 58})

		ssf3_text_mid(u, SSF3_NAME, "WAITING FOR A CHALLENGER", cx, 142, SSF3_MAGENTA)
		ssf3_text_mid_fit(u, ui.BODY, "First to join challenges the champion. Winner stays; the loser may re-queue.", cx, 164, view_w - 2 * SSF3_MARGIN - 40, SSF3_MUTED)
		return
	}

	// In practice the challenger is the idle Training Dummy (slot NO_SLOT): draw it like
	// any other side. In a rated match a missing side is only drawn in Match_End.
	for side in 0 ..< 2 {
		ff := &frame.fighters[side]
		if ff.slot == net.SSF3_NO_SLOT && state.phase != .Match_End && !state.practice do continue
		ssf3_draw_fighter(match, u, l, ff, seconds)
	}

	for &p in frame.projectiles {
		if !p.active do continue
		sx := l.stage_x0 + clamp(p.x, -80, SSF3_STAGE_MAX_X + 80) * l.k
		sy := l.ground_y - clamp(p.y, 0, SSF3_STAGE_MAX_Y) * l.y_scale
		owner := clamp(int(p.owner), 0, 1)
		dir := f32(-1) if frame.fighters[owner].facing_left else f32(1)
		col := ssf3_projectile_color(p.kind)
		ui.glow(u, sx, sy, 30, {col.r, col.g, col.b, 94})
		// Soldat's own spark sprites: a short trail of the same fire/jet/spark image with
		// the projectile's colour, then the brighter leading sprite. The blue Hadouken
		// uses the white jet flame (tinted blue) so its pixels stay blue; the other powers
		// use the original fire/flame/spark art. No flat circles or blocks.
		kind := draw.Ssf3_Sprite.Fire
		if p.kind == 0 do kind = .Jet
		else if p.kind == 2 do kind = .Spark
		else if p.kind == 1 || p.kind == 3 do kind = .Flame
		for i in 0 ..< 4 {
			back := f32(i + 1) * 13.0
			trail_col := rl.Color{col.r, col.g, col.b, u8(126 - i * 26)}
			ssf3_sprite(match, u, kind, sx - dir * back, sy + f32(i - 1) * 1.4, 26 - f32(i) * 4.0, frand_angle(p.x, seconds, i), trail_col)
		}
		ssf3_sprite(match, u, kind, sx, sy, 40, frand_angle(p.x, seconds, 0) * 0.25, col)
		ssf3_sprite(match, u, .Fire, sx + dir * 5, sy - 2, 18, -frand_angle(p.x, seconds, 1), {255, 255, 245, 220})
	}

	// The combo counter, over the fighter landing the hits.
	combo := max(int(frame.fighters[0].combo), int(frame.fighters[1].combo))
	if state.phase == .Fighting && combo >= 2 {
		side := 0 if frame.fighters[0].state == .Attack || frame.fighters[1].state != .Attack else 1
		ff := &frame.fighters[side]
		dir := f32(-1) if ff.facing_left else f32(1)
		px := l.stage_x0 + clamp(ff.x, 0, SSF3_STAGE_MAX_X) * l.k + dir * 10
		py := l.ground_y - clamp(ff.y, 0, SSF3_STAGE_MAX_Y) * l.y_scale - l.fig_h - 28
		py = max(py, SSF3_ARENA_TOP + 8)
		text := fmt.tprintf("%d HIT COMBO", combo)
		tw := ui.width_of(u, SSF3_NAME, text) + 20
		ui.rrect(u, px - tw / 2, py - 2, tw, 21, 5, {20, 14, 24, 225})
		ssf3_text_mid(u, SSF3_NAME, text, px, py + 1, SSF3_MAGENTA)
	}

	// Practice is continuous: no countdown, KO, round or match-result banners; the top
	// says PRACTICE instead of the clock and a KO simply resets both fighters on the server.
	if state.practice {
		// Practice: only the get-ready countdown; no KO, round-end or match-result banner.
		if state.phase == .Countdown {
			bw := f32(250)
			ui.box(u, cx - bw / 2, 124, bw, 94, SSF3_PANEL, SSF3_MAGENTA)
			ssf3_text_mid(u, SSF3_BIG, fmt.tprintf("%d", online.ssf3_countdown(timer)), cx, 130, SSF3_MAGENTA)
			ssf3_text_mid(u, SSF3_NAME, "PRACTICE  ·  GET READY", cx, 191, SSF3_TEXT)
		}
	} else {
		switch state.phase {
	case .Countdown:
		bw := f32(250)
		ui.box(u, cx - bw / 2, 124, bw, 94, SSF3_PANEL, SSF3_MAGENTA)
		ssf3_text_mid(u, SSF3_BIG, fmt.tprintf("%d", online.ssf3_countdown(timer)), cx, 130, SSF3_MAGENTA)
		ssf3_text_mid(u, SSF3_NAME, fmt.tprintf("ROUND %d  ·  GET READY", state.round), cx, 191, SSF3_TEXT)
	case .Fighting:
		if timer + 45 > online.SSF3_ROUND_TICKS {
			ui.rrect(u, cx - 70, 122, 140, 38, 8, SSF3_PANEL)
			ssf3_text_mid(u, SSF3_BIG, "FIGHT!", cx, 124, SSF3_MAGENTA)
		}
	case .Round_End:
		h0, h1 := int(frame.fighters[0].health), int(frame.fighters[1].health)
		ko := frame.fighters[0].state == .KO || frame.fighters[1].state == .KO || h0 == 0 || h1 == 0
		bw := f32(370)
		by := f32(124)
		ui.box(u, cx - bw / 2, by, bw, 84, SSF3_PANEL, SSF3_MAGENTA)
		ssf3_text_mid(u, ui.SECTION, fmt.tprintf("ROUND %d  ·  %s", state.round, "KO!" if ko else "TIME!"), cx, by + 9, SSF3_YELLOW if ko else SSF3_MUTED)
		headline := "DRAW ROUND"
		if h0 > h1 {
			headline = fmt.tprintf("%s TAKES THE ROUND", ssf3_side_name(state, &frame.fighters[0]))
		} else if h1 > h0 {
			headline = fmt.tprintf("%s TAKES THE ROUND", ssf3_side_name(state, &frame.fighters[1]))
		}
		ssf3_text_mid_fit(u, SSF3_NAME, headline, cx, by + 32, bw - 24, SSF3_TEXT)
		decided := state.champion_rounds >= 2 || state.challenger_rounds >= 2 || state.round >= 3
		ssf3_text_mid(u, ui.TINY, "Match result coming up..." if decided else "Next round starting...", cx, by + 59, SSF3_MUTED)
	case .Match_End:
		pw := min(f32(440), view_w - 2 * SSF3_MARGIN - 24)
		px := cx - pw / 2
		py := f32(118)
		ph := f32(158)
		ui.box(u, px, py, pw, ph, SSF3_PANEL, SSF3_MAGENTA)
		ssf3_text_mid(u, ui.SECTION, "MATCH RESULT", cx, py + 9, SSF3_MAGENTA)
		if state.winner_slot != net.SSF3_NO_SLOT && state.winner_name.length > 0 {
			wname := utils.short_string_text(&state.winner_name)
			lname := utils.short_string_text(&state.loser_name)
			wside := 0 if frame.fighters[0].slot == state.winner_slot else 1
			wf := ssf3_frame_power_text(&frame.fighters[wside])
			lf := ssf3_frame_power_text(&frame.fighters[1 - wside])
			ssf3_text_mid_fit(u, SSF3_NAME, fmt.tprintf("%s WINS", wname), cx, py + 28, pw - 24, SSF3_TEXT)
			ssf3_text_mid_fit(u, ui.BODY, fmt.tprintf("%s (%s) defeated %s (%s)", wname, wf, lname, lf), cx, py + 48, pw - 24, SSF3_MUTED)
			ssf3_text_mid(u, ui.BOLD, fmt.tprintf("ROUNDS  %d - %d", state.champion_rounds, state.challenger_rounds), cx, py + 67, SSF3_TEXT)
			if state.winner_mmr > 0 {
				sign := "+" if state.winner_gain >= 0 else ""
				ssf3_text_mid_fit(u, ui.BOLD, fmt.tprintf("WINNER MMR  %d  (%s%d)   ·   LOSER MMR  %d", state.winner_mmr, sign, state.winner_gain, state.loser_mmr), cx, py + 88, pw - 24, SSF3_LIME)
			} else {
				ssf3_text_mid(u, ui.BODY, "Unrated match · no MMR recorded", cx, py + 88, SSF3_MUTED)
			}
		} else {
			cname := utils.short_string_text(&state.champion.name)
			cside := ssf3_frame_side_for_slot(frame, state.champion.slot)
			cf := ssf3_frame_power_text(&frame.fighters[cside])
			ssf3_text_mid(u, SSF3_NAME, "DRAW", cx, py + 30, SSF3_TEXT)
			ssf3_text_mid_fit(u, ui.BODY, fmt.tprintf("No rating change · %s (%s) stays champion", cname, cf), cx, py + 54, pw - 24, SSF3_MUTED)
		}
		next_text := "Waiting for a challenger..."
		if state.queue_count > 0 do next_text = fmt.tprintf("Next challenger steps up in %ds", online.ssf3_countdown(timer))
		ssf3_text_mid(u, ui.TINY, next_text, cx, py + ph - 24, SSF3_TEXT)
	case .Inactive, .Waiting:
		}
	}
}

// A bind key's name as the help shows it: the mouse and arrows short, a keyboard key in
// capitals, modifiers and combinations as written ("ALT+E").
@(private = "file")
ssf3_key_text :: proc(name: string) -> string {
	switch name {
	case "":           return "-"
	case "mouse1":     return "LMB"
	case "mouse2":     return "RMB"
	case "mouse3":     return "MMB"
	case "mouse4":     return "M4"
	case "mouse5":     return "M5"
	case "mwheelup":   return "Wheel+"
	case "mwheeldown": return "Wheel-"
	case "leftarrow":  return "Left"
	case "rightarrow": return "Right"
	case "uparrow":    return "Up"
	case "downarrow":  return "Down"
	case "space":      return "Space"
	case "shift":      return "Shift"
	case "ctrl":       return "Ctrl"
	case "alt":        return "Alt"
	case "enter":      return "Enter"
	case "tab":        return "Tab"
	}
	return strings.to_upper(name, context.temp_allocator)
}

// One SSF3 action's two keys as the help shows them: "LMB/J", or the one key bound, or
// "-" when the action is unbound.
@(private = "file")
ssf3_bind_pair :: proc(config: ^res.Client_Config, command: string) -> string {
	keys := input.binds_of(config.ssf3_binds, res.SSF3_DEFAULT_BINDS[:], command)
	if keys[0] == "" && keys[1] == "" do return "-"
	if keys[1] == "" do return ssf3_key_text(keys[0])
	return fmt.tprintf("%s/%s", ssf3_key_text(keys[0]), ssf3_key_text(keys[1]))
}

// The primary (first) key bound to `command`, for the compact controls help line; "-"
// when nothing is bound. The Keybinds page shows both keys.
@(private = "file")
ssf3_bind_first :: proc(config: ^res.Client_Config, command: string) -> string {
	keys := input.binds_of(config.ssf3_binds, res.SSF3_DEFAULT_BINDS[:], command)
	if keys[0] == "" do return "-"
	return ssf3_key_text(keys[0])
}

@(private = "file")
ssf3_draw_controls :: proc(match: ^Match, u: ^ui.Ui, l: ^SSF3_Layout, state: ^net.Msg_SSF3_State) {
	view_w := l.w
	interactive := !hud.menus_any_open(&match.hud.menus) && !match.in_settings
	point := match.input.cursor

	// The controls sit in the dark arcade panel below the arena: the primary/secondary
	// power chips with join/leave, and the selected powers' inputs. Movement is ordinary
	// Soldat movement, so it is not explained here.
	ui.rect(u, 0, SSF3_CONTROLS_Y, view_w, ui.VIEW_HEIGHT, {10, 5, 28, 242})
	ui.rect(u, 0, SSF3_CONTROLS_Y, view_w, SSF3_CONTROLS_Y + 2, SSF3_MAGENTA)

	// Online: two rows of power chips (primary specials, then secondary powers). Offline:
	// the custom loadout built on the training page, shown as a summary.
	if l.offline {
		primary := online.ssf3_primary_power_info(match.ssf3_offline.primary_power)
		secondary := online.ssf3_secondary_power_info(match.ssf3_offline.secondary_power)
		custom_line := fmt.tprintf("CUSTOM LOADOUT  ·  P: %s (%d)  ·  U: %s (%d)",
			primary.name, primary.damage, secondary.name, secondary.damage)
		ui.write(u, SSF3_CHIP_NAME, ssf3_fit(u, SSF3_CHIP_NAME, custom_line, l.leave.x - SSF3_MARGIN - 8), {SSF3_MARGIN, 386}, SSF3_TEXT)
		ui.write(u, SSF3_CHIP_LINE, "Change powers on the SSF3 training page in the main menu.", {SSF3_MARGIN, 404}, SSF3_MUTED)
	} else {
		chip_state :: proc(u: ^ui.Ui, b: Ssf3_Box, label: string, chosen, enabled, hot: bool, col: rl.Color) {
			fill, border := SSF3_PANEL, SSF3_PANEL_LINE
			if chosen {
				fill, border = SSF3_PANEL_HOT, SSF3_YELLOW
			} else if hot {
				fill, border = SSF3_PANEL_HOT, SSF3_CYAN
			}
			if !enabled && !chosen do fill, border = {20, 12, 38, 190}, {90, 70, 140, 100}
			ui.box(u, b.x, b.y, b.w, b.h, fill, border)
			c := col
			if !enabled && !chosen do c = {c.r, c.g, c.b, 120}
			ui.rrect(u, b.x + 4, b.y + 3, 3, b.h - 6, 1.5, c)
			tw := b.w - 12
			ui.write(u, SSF3_CHIP_LINE, ssf3_fit(u, SSF3_CHIP_LINE, label, tw), {b.x + 9, b.y + 2}, SSF3_TEXT if enabled || chosen else SSF3_FAINT)
		}
		enabled := l.picker_enabled
		primary_col := rl.Color{120, 190, 255, 255}
		secondary_col := rl.Color{255, 190, 96, 255}
		for power in net.SSF3_Primary_Power {
			i := int(power)
			b := l.primary_chips[i]
			chosen := l.selected_primary == power
			hot := interactive && enabled && ssf3_inside(point, b.x, b.y, b.w, b.h)
			chip_state(u, b, fmt.tprintf("P · %s", online.ssf3_primary_chip_label(power)), chosen, enabled, hot, primary_col)
		}
		for power in net.SSF3_Secondary_Power {
			i := int(power)
			b := l.secondary_chips[i]
			chosen := l.selected_secondary == power
			hot := interactive && enabled && ssf3_inside(point, b.x, b.y, b.w, b.h)
			chip_state(u, b, fmt.tprintf("U · %s", online.ssf3_secondary_chip_label(power)), chosen, enabled, hot, secondary_col)
		}
	}

	join_hot := !l.offline && interactive && l.join_enabled && ssf3_inside(point, l.join.x, l.join.y, l.join.w, l.join.h)
	leave_hot := interactive && l.leave_enabled && ssf3_inside(point, l.leave.x, l.leave.y, l.leave.w, l.leave.h)
	if !l.offline do ssf3_draw_button(u, l.join, l.join_caption, l.join_enabled, l.join_enabled, join_hot)
	leave_caption := "BACK TO MENU" if l.offline else "LEAVE SSF3"
	ssf3_draw_button(u, l.leave, leave_caption, l.leave_enabled && (l.offline || !l.join_enabled), l.leave_enabled, leave_hot)

	// The selected powers: exactly how to do the primary special and the secondary power,
	// with the keys bound right now. Nothing about movement.
	config := match.config
	primary_info := online.ssf3_primary_power_info(l.selected_primary)
	secondary_info := online.ssf3_secondary_power_info(l.selected_secondary)
	primary_hint, primary_label, secondary_label := primary_info.hint, primary_info.name, secondary_info.name
	special_cmd := "+ssf3_heavy" if strings.contains(primary_hint, "Heavy") else "+ssf3_light"
	special_keys := ssf3_bind_pair(config, special_cmd)
	power_keys := ssf3_bind_pair(config, "+ssf3_secondary")
	kick_keys := ssf3_bind_pair(config, "+ssf3_kick")
	line1 := fmt.tprintf("SPECIAL  %s  [%s]", primary_label, primary_hint)
	line1 = fmt.tprintf("%s · %s", line1, special_keys)
	line2 := fmt.tprintf("POWER  %s  [Secondary: %s]  ·  3s cooldown", secondary_label, power_keys)
	ui.write(u, SSF3_HELP, ssf3_fit(u, SSF3_HELP, line1, view_w - 2 * SSF3_MARGIN), {SSF3_MARGIN, 426}, SSF3_CYAN_HOT)
	ui.write(u, SSF3_HELP, ssf3_fit(u, SSF3_HELP, line2, view_w - 2 * SSF3_MARGIN), {SSF3_MARGIN, 440}, SSF3_YELLOW)
	ui.write(u, SSF3_HELP, ssf3_fit(u, SSF3_HELP, fmt.tprintf("KICK  feet  [%s]", kick_keys), view_w - 2 * SSF3_MARGIN), {SSF3_MARGIN, 454}, SSF3_MUTED)
}

// The backdrop: the supplied Soldat map image (SSF3_BG_IMAGE), fitted whole (contained,
// never cropped) into the arena band in its own premultiplied flush behind the fighters.
// It is horizontally centred and letterboxed if the view is wider than its 1926x686
// aspect and bottom-aligned; the fighters' floor is halfway between the old deck line and
// the picture's bottom edge. Neon
// glows, a deep purple sky and the top/controls bands frame it. Without the
// picture, a placeholder panel stands in for it. It does not depend on the waiting room's
// map or the minimap; it is always this image.
@(private = "file")
ssf3_draw_backdrop :: proc(match: ^Match, u: ^ui.Ui, l: ^SSF3_Layout) {
	_ = match // the backdrop is always the supplied Soldat map image
	view_w := l.w
	view_h := f32(ui.VIEW_HEIGHT)
	// Deep arcade-purple sky behind the letterboxed picture, with neon glows at the sides.
	ui.shade(u, 0, 0, view_w, view_h, SSF3_BG_TOP, SSF3_BG_BOTTOM, false)
	ui.glow(u, view_w * 0.08, l.ground_y + 30, 260, {255, 64, 176, 44})
	ui.glow(u, view_w * 0.92, l.ground_y + 30, 260, {0, 238, 255, 40})
	tex := ssf3_background_texture()
	if tex.id != 0 {
		// The whole image, fitted inside the arena band: contain, never cover/crop.
		corners := [4][2]f32{
			{l.bg_x, l.bg_y},
			{l.bg_x + l.bg_w, l.bg_y},
			{l.bg_x + l.bg_w, l.bg_y + l.bg_h},
			{l.bg_x, l.bg_y + l.bg_h},
		}
		for &c in corners do c *= u.scale
		image := draw.Atlas_Image{texture = tex, uv = {0, 0}, uv_size = {1, 1}}
		tint := utils.Rgba{255, 255, 255, 255}
		rlgl.DrawRenderBatchActive() // whatever the world left, before the picture's own flush
		rl.BeginBlendMode(.ALPHA_PREMULTIPLY)
		draw.draw_quad(image, corners, {{0, 0}, {1, 0}, {1, 1}, {0, 1}}, {tint, tint, tint, tint})
		rlgl.DrawRenderBatchActive()
		rl.EndBlendMode()
	} else {
		ui.box(u, l.bg_x, l.bg_y, l.bg_w, l.bg_h, {30, 14, 66, 255}, SSF3_PANEL_LINE)
	}

	// Neon frame around the picture and the floor line along the deck; the top HUD band
	// and the controls band stay clear of it.
	ui.rect(u, l.bg_x, l.bg_y, l.bg_x + l.bg_w, l.bg_y + 2, {0, 238, 255, 110})
	ui.rect(u, l.bg_x, l.bg_y + l.bg_h - 2, l.bg_x + l.bg_w, l.bg_y + l.bg_h, {255, 64, 176, 120})
	ui.rect(u, l.stage_x0, l.ground_y, l.stage_x1, l.ground_y + 1.5, {255, 255, 255, 70})
	ui.rect(u, 0, 0, view_w, SSF3_ARENA_TOP, {8, 4, 22, 186})
	ui.rect(u, 0, SSF3_CONTROLS_Y, view_w, view_h, {10, 5, 28, 236})
}

// The gather-queue strip: a mini-game sits above the public gather queue, and a gather
// starting at 6 ends it. The queue's state is the same the Gather page and DM bar show.
@(private = "file")
ssf3_draw_strip :: proc(match: ^Match, u: ^ui.Ui, l: ^SSF3_Layout) {
	view_w := l.w
	ui.rect(u, 0, SSF3_STRIP_Y, view_w, SSF3_STRIP_Y + SSF3_STRIP_H, {12, 5, 32, 238})
	ui.rule(u, SSF3_MARGIN, view_w - SSF3_MARGIN, SSF3_STRIP_Y + SSF3_STRIP_H, SSF3_PANEL_LINE)
	text := "MINI-GAME  ·  GATHER QUEUE  ·  waiting for the server"
	color := SSF3_MUTED
	if ssf3_offline_active(match) {
		text = "MINI-GAME  ·  OFFLINE TRAINING  ·  TRAINING DUMMY  ·  NO RATING"
		color = SSF3_CYAN
	} else if n := match.line; n != nil && n.gather_known {
		pui := online.gather_party_ui(&n.gather, &n.gather_party, n.gather_party_known, u8(match.me), n.hello.token.length > 0)
		line, kind := online.gather_public_queue_line(&n.gather, &pui)
		color = SSF3_MAGENTA if kind == .In else SSF3_TEXT if kind == .Waiting else SSF3_MUTED
		text = fmt.tprintf("MINI-GAME  ·  %s  ·  gather at 6 ends SSF3", line)
	}
	ssf3_text_mid_fit(u, ui.TINY, text, l.cx, SSF3_STRIP_Y + (SSF3_STRIP_H - 11.4) / 2, view_w - 2 * SSF3_MARGIN, color)
}

// The full-screen SSF3 overlay: replaces the HUD and the gather panel while active.
ssf3_draw :: proc(match: ^Match, u: ^ui.Ui, config: ^res.Client_Config, data: ^hud.Hud_Data) {
	state := ssf3_state_ptr(match)
	if state == nil do return
	view_w := u.width
	l := ssf3_overlay_layout(match, view_w)
	frame, timer := ssf3_frame_view(match)
	ssf3_play_sounds(match, state, &frame)
	seconds := f32(rl.GetTime())

	// The shapes are wound either way: culling stays off while they are drawn, and the
	// caller flushes the batch before turning it back on (match_draw).
	rlgl.DisableBackfaceCulling()

	ssf3_draw_backdrop(match, u, &l)
	ssf3_draw_strip(match, u, &l)
	ssf3_draw_top(u, &l, state, &frame, timer)
	ssf3_draw_stage(match, u, &l, state, &frame, timer, seconds)
	ssf3_draw_controls(match, u, &l, state)

	// Player chat only, on dark plates over the arena's upper-left, expiring on its own;
	// the prompt is on a dark bar above the help while a line is typed. Offline training
	// has no server chat.
	if !l.offline {
		hud.draw_ssf3_chat_over(u, &match.hud.feed, SSF3_MARGIN + 2, SSF3_ARENA_TOP + 8, view_w - 2 * SSF3_MARGIN - 8, 6)
		if prompt_up(match) {
			ui.rect(u, 0, 404, view_w, 426, {10, 5, 28, 240})
			hud.draw_prompt(u, data)
		}
	}

	// The cursor over the overlay's buttons; when the Escape menu is up, the HUD's own
	// menu drawing puts its pointer on top instead.
	if .Escape not_in match.hud.menus.open && !match.in_settings {
		graphics := &config.graphics
		hud.pointer_draw(u, &match.hud.art, match.input.cursor, rl.Color(graphics.cursor_color), f32(clamp(graphics.cursor_size, 50, 200)) / 100)
		rl.EndBlendMode() // the pointer's picture is premultiplied; the shapes are not
	}
}
