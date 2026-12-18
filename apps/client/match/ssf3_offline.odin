package match

import sim "../../../core/game"
import net "../../../core/network"
import res "../../../core/resources"
import "../../../core/utils"
import "../online"

// Offline SSF3 training: a local, practice-only copy of the gather server's SSF3
// simulation, using the same final tuning values (2x motion, 6x gravity, 4x side-jump
// lift, jet/backflip burst). The server owns the rated/online game; this lets the client run the same
// flat core-Soldat arena, punches, specials, powers, jet/backflip boost and Training Dummy
// without a server, account or gather queue. The online overlay reads the same state and
// frame types, so both use one fighting screen.
//
// Keep this in step with apps/server/ssf3.odin and ssf3_arena.odin when SSF3 moves.

// Tunables, matching the server's SSF3.
SSF3_OFF_ROUND_SECONDS :: 60
SSF3_OFF_INPUT_WINDOW :: 25
SSF3_OFF_MAX_ROUNDS :: 3
SSF3_OFF_START_HEALTH :: 100
SSF3_OFF_STAGE_MIN :: f32(0.0)
SSF3_OFF_STAGE_MAX :: f32(2000.0)
SSF3_OFF_START_X_0 :: f32(500.0)
SSF3_OFF_START_X_1 :: f32(1500.0)
SSF3_OFF_BLOCK_DAMAGE_PERCENT :: i32(20)
SSF3_OFF_PROJECTILE_Y :: f32(165.0)
SSF3_OFF_PROJECTILE_HALF_WIDTH :: f32(40.0)
SSF3_OFF_PROJECTILE_HALF_HEIGHT :: f32(26.0)
SSF3_OFF_HAND_HEIGHT :: f32(165.0)
SSF3_OFF_HAND_FORWARD :: f32(40.0)
SSF3_OFF_HURT_PAD :: f32(3.0)
SSF3_OFF_CORE_X_SCALE :: f32(9.0)
SSF3_OFF_CORE_Y_SCALE :: f32(11.7)
SSF3_OFF_JET_BOOST_SPEED :: f32(18.214) // horizontal burst on the normal jet/backflip move
SSF3_OFF_SECONDARY_COOLDOWN :: 180

SSF3_OFF_ARENA_WIDTH :: f32(2000)
SSF3_OFF_ARENA_HEIGHT :: f32(800)
SSF3_OFF_ARENA_JET_FUEL :: i32(0)
SSF3_OFF_MOTION_SCALE :: f32(2.0)
SSF3_OFF_GRAVITY_SCALE :: f32(6)
SSF3_OFF_JUMP_SCALE :: f32(2.88675)
SSF3_OFF_SIDE_JUMP_SCALE :: f32(4)
SSF3_OFF_FLOOR_Y :: f32(0)
SSF3_OFF_BODY_FEET_OFFSET :: f32(2)

SSF3_OFF_QUEUE_MAX :: net.SSF3_QUEUE_MAX
SSF3_OFF_PROJECTILES_MAX :: net.SSF3_PROJECTILES_MAX
SSF3_OFF_NO_SLOT :: net.SSF3_NO_SLOT
SSF3_OFF_FIGHTER_COUNT :: net.SSF3_FIGHTER_COUNT
SSF3_OFF_DUMMY_NAME :: "Training Dummy"

Ssf3_Off_Projectile :: struct {
	active:    bool,
	owner:     u8,
	x, y:      f32,
	vx:        f32,
	kind:      u8,
	damage:    i32,
	hitstun:   int,
	blockstun: int,
	pushback:  f32,
}

Ssf3_Off_Fighter :: struct {
	slot:           u8,
	character:      net.SSF3_Fighter,
	x, y:           f32,
	vx:             f32,
	vy:             f32,
	facing_left:    bool,
	health:         i32,
	state:          net.SSF3_Fighter_State,
	attack:         net.SSF3_Attack,
	attack_frame:   int,
	attack_hit:     bool,
	attack_spawned: bool,
	hitstun:        int,
	blockstun:      int,
	blocking:       bool,
	grounded:       bool,
	crouching:      bool,
	jetting:        bool,
	fuel:           u8,
	legs:           u8,
	legs_frame:     u8,
	body_anim:      u8,
	body_frame:     u8,
	attack_dir:     f32,
	hurt_x0, hurt_x1, hurt_y0, hurt_y1: f32,
	secondary_cd:   int,
	combo:          u8,
	input:          net.Msg_SSF3_Input,
	prev_input:     net.Msg_SSF3_Input,
	hist:           [SSF3_OFF_INPUT_WINDOW]u8,
	hist_len:       int,
}

Ssf3_Off_Arena :: struct {
	polymap:   res.Poly_Map,
	world:     sim.World,
	ready:     bool,
	resources: ^sim.Resources,
}

Ssf3_Offline :: struct {
	active:            bool,
	phase:             net.SSF3_Phase,
	practice:          bool,
	round:             int,
	champion:          net.SSF3_Player,
	challenger:        net.SSF3_Player,
	fighters:          [2]Ssf3_Off_Fighter,
	projectiles:       [SSF3_OFF_PROJECTILES_MAX]Ssf3_Off_Projectile,
	timer:             u16,
	champion_rounds:   u8,
	challenger_rounds: u8,
	total_health:      [2]i32,
	state_dirty:       bool,
	arena:             Ssf3_Off_Arena,
	resources:         ^sim.Resources,
	state:             net.Msg_SSF3_State,
	frame:             net.Msg_SSF3_Frame,
	frame_known:       bool,
	selected:          net.SSF3_Fighter,
	primary_power:    net.SSF3_Primary_Power,
	secondary_power:  net.SSF3_Secondary_Power,
	input:             net.Msg_SSF3_Input,
}

ssf3_off_reach :: proc(c: net.SSF3_Fighter) -> f32 {
	switch c {
	case .Ryu:     return 75.0
	case .Ken:     return 70.0
	case .Blanka:  return 62.0
	case .Dhalsim: return 120.0 // longer normal reach
	}
	return 75.0
}

ssf3_off_light_damage :: proc(c: net.SSF3_Fighter) -> i32 {
	switch c {
	case .Ryu:     return 5
	case .Ken:     return 4
	case .Blanka:  return 4
	case .Dhalsim: return 5
	}
	return 5
}

ssf3_off_heavy_damage :: proc(c: net.SSF3_Fighter) -> i32 {
	switch c {
	case .Ryu:     return 10
	case .Ken:     return 11
	case .Blanka:  return 9
	case .Dhalsim: return 10
	}
	return 10
}

Ssf3_Off_Attack_Def :: struct {
	startup:        int,
	active:         int,
	recovery:       int,
	damage:         i32,
	range:          f32,
	hitstun:        int,
	blockstun:      int,
	pushback:       f32,
	projectile:     bool,
	projectile_speed: f32,
	step:           f32, // forward x step applied when the attack starts
	hop_vy:         f32, // upward velocity applied when the attack starts (airborne uppercut)
	advance:        f32, // forward x movement per tick during startup+active (rolling attack)
	hit_height:     f32,
	hit_half_height: f32,
}

// The frame data of one attack for one character. Tuned so a light hit's recovery leaves
// enough time to press heavy and chain before the light's hitstun ends.
ssf3_off_kick_damage :: proc(c: net.SSF3_Fighter) -> i32 {
	switch c {
	case .Ryu, .Dhalsim: return 8
	case .Ken, .Blanka: return 7
	}
	return 7
}

ssf3_off_attack_def :: proc(
	character: net.SSF3_Fighter,
	primary: net.SSF3_Primary_Power,
	secondary: net.SSF3_Secondary_Power,
	attack: net.SSF3_Attack,
) -> Ssf3_Off_Attack_Def {
	switch attack {
	case .Light:
		return {
			startup = 4, active = 4, recovery = 7,
			damage = ssf3_off_light_damage(character), range = ssf3_off_reach(character),
			hitstun = 22, blockstun = 10, pushback = 10.0,
			hit_height = 175.0, hit_half_height = 30.0,
		}
	case .Heavy:
		return {
			startup = 7, active = 5, recovery = 14,
			damage = ssf3_off_heavy_damage(character), range = ssf3_off_reach(character),
			hitstun = 26, blockstun = 14, pushback = 16.0,
			hit_height = 175.0, hit_half_height = 32.0,
		}
	case .Kick:
		return {
			startup = 6, active = 4, recovery = 12,
			damage = ssf3_off_kick_damage(character), range = 82.0,
			hitstun = 24, blockstun = 12, pushback = 14.0,
			hit_height = 42.0, hit_half_height = 30.0,
		}
	case .Special:
		info := online.ssf3_primary_power_info(primary)
		switch primary {
		case .Hadouken:
			return {startup = 8, active = 2, recovery = 18, damage = info.damage, hitstun = 20, blockstun = 12, pushback = 14.0, projectile = true, projectile_speed = 9.0}
		case .Shoryuken:
			return {startup = 5, active = 6, recovery = 18, damage = info.damage, range = 85.0, hitstun = 28, blockstun = 16, pushback = 18.0, hit_height = 165.0, hit_half_height = 85.0}
		case .Electric_Thunder:
			return {startup = 5, active = 8, recovery = 16, damage = info.damage, range = 85.0, hitstun = 22, blockstun = 14, pushback = 12.0, hit_height = 95.0, hit_half_height = 90.0}
		case .Yoga_Fire:
			return {startup = 9, active = 2, recovery = 20, damage = info.damage, hitstun = 22, blockstun = 12, pushback = 14.0, projectile = true, projectile_speed = 8.0}
		}
	case .Secondary:
		info := online.ssf3_secondary_power_info(secondary)
		switch secondary {
		case .Shoryuken:
			return {startup = 4, active = 7, recovery = 20, damage = info.damage, range = 75.0, hitstun = 32, blockstun = 18, pushback = 20.0, hop_vy = 7.0, hit_height = 150.0, hit_half_height = 90.0}
		case .Hadouken:
			return {startup = 7, active = 2, recovery = 16, damage = info.damage, hitstun = 22, blockstun = 12, pushback = 14.0, projectile = true, projectile_speed = 10.0}
		case .Rolling_Attack:
			return {startup = 4, active = 6, recovery = 14, damage = info.damage, range = 85.0, hitstun = 26, blockstun = 14, pushback = 16.0, advance = 4.0, hit_height = 45.0, hit_half_height = 35.0}
		case .Yoga_Flame:
			return {startup = 6, active = 6, recovery = 20, damage = info.damage, range = 150.0, hitstun = 26, blockstun = 14, pushback = 16.0, hit_height = 115.0, hit_half_height = 70.0}
		}
	case .None:
	}
	return {}
}

// ── Facing-relative direction history and specials ────────────────────────────────

Ssf3_Off_Dir :: enum u8 {
	Neutral,
	Forward,
	Back,
	Up,
	Down,
	Down_Forward,
	Down_Back,
	Up_Forward,
	Up_Back,
}

ssf3_off_dir_symbol :: proc(f: ^Ssf3_Off_Fighter, dir_bits: u8) -> u8 {
	forward_bit := net.SSF3_INPUT_LEFT if f.facing_left else net.SSF3_INPUT_RIGHT
	back_bit := net.SSF3_INPUT_RIGHT if f.facing_left else net.SSF3_INPUT_LEFT
	down := (dir_bits & net.SSF3_INPUT_DOWN) != 0 && (dir_bits & net.SSF3_INPUT_UP) == 0
	up := (dir_bits & net.SSF3_INPUT_UP) != 0 && !down
	forward := (dir_bits & forward_bit) != 0 && (dir_bits & back_bit) == 0
	back := (dir_bits & back_bit) != 0 && (dir_bits & forward_bit) == 0
	if down {
		if forward do return u8(Ssf3_Off_Dir.Down_Forward)
		if back do return u8(Ssf3_Off_Dir.Down_Back)
		return u8(Ssf3_Off_Dir.Down)
	}
	if up {
		if forward do return u8(Ssf3_Off_Dir.Up_Forward)
		if back do return u8(Ssf3_Off_Dir.Up_Back)
		return u8(Ssf3_Off_Dir.Up)
	}
	if forward do return u8(Ssf3_Off_Dir.Forward)
	if back do return u8(Ssf3_Off_Dir.Back)
	return u8(Ssf3_Off_Dir.Neutral)
}

ssf3_off_dir_is_down :: proc(sym: u8) -> bool {
	d := Ssf3_Off_Dir(sym)
	return d == .Down || d == .Down_Forward || d == .Down_Back
}

ssf3_off_dir_is_forward :: proc(sym: u8) -> bool {
	d := Ssf3_Off_Dir(sym)
	return d == .Forward || d == .Down_Forward || d == .Up_Forward
}

ssf3_off_dir_is_back :: proc(sym: u8) -> bool {
	d := Ssf3_Off_Dir(sym)
	return d == .Back || d == .Down_Back || d == .Up_Back
}

// Whether this attack press, with the fighter's last-25-tick direction history, is the
// character's special. The two directions may be held together or come in either order
// (and a held Down counts for Blanka's double-Down), so real-play input never loses it:
//   Ryu     Down, Forward + Light  → Hadouken
//   Ken     Forward, Down + Heavy  → Shoryuken
//   Blanka  Down, Down + Light     → Electric Thunder
//   Dhalsim Back, Down + Heavy     → Yoga Fire
ssf3_off_special_match :: proc(f: ^Ssf3_Off_Fighter, button: net.SSF3_Attack) -> bool {
	has_down, has_forward, has_back := false, false, false
	for i in 0 ..< f.hist_len {
		if ssf3_off_dir_is_down(f.hist[i]) do has_down = true
		if ssf3_off_dir_is_forward(f.hist[i]) do has_forward = true
		if ssf3_off_dir_is_back(f.hist[i]) do has_back = true
	}
	switch f.character {
	case .Ryu:     return button == .Light && has_down && has_forward
	case .Ken:     return button == .Heavy && has_forward && has_down
	case .Blanka:  return button == .Light && has_down
	case .Dhalsim: return button == .Heavy && has_back && has_down
	}
	return false
}

// ── Simulation primitives ─────────────────────────────────────────────────────────

// The movement half of an SSF3 input, as the core game's buttons. The jet is held; the
// prone key is a fresh press, as Soldat's one-shot prone button.
ssf3_off_move_buttons :: proc(input: net.Msg_SSF3_Input, new_prone: bool) -> sim.Buttons {
	buttons: sim.Buttons
	if (input.dir & net.SSF3_INPUT_LEFT) != 0 do buttons += {.Left}
	if (input.dir & net.SSF3_INPUT_RIGHT) != 0 do buttons += {.Right}
	if (input.dir & net.SSF3_INPUT_UP) != 0 do buttons += {.Jump}
	if (input.dir & net.SSF3_INPUT_DOWN) != 0 do buttons += {.Crouch}
	if (input.extra & net.SSF3_INPUT_JET) != 0 do buttons += {.Jet}
	if new_prone do buttons += {.Prone}
	return buttons
}

ssf3_off_push_input :: proc(f: ^Ssf3_Off_Fighter, sym: u8) {
	if f.hist_len < SSF3_OFF_INPUT_WINDOW {
		f.hist[f.hist_len] = sym
		f.hist_len += 1
		return
	}
	for i in 0 ..< SSF3_OFF_INPUT_WINDOW - 1 do f.hist[i] = f.hist[i + 1]
	f.hist[SSF3_OFF_INPUT_WINDOW - 1] = sym
}

// Start the best standing attack the fresh inputs allow: primary specials, then the
// secondary on a ready cooldown, then heavy, then light. Returns false if none starts.
ssf3_off_try_start_attack :: proc(o: ^Ssf3_Offline, i: int) -> bool {
	f := &o.fighters[i]
	input := f.input
	new_light := (input.buttons & net.SSF3_INPUT_LIGHT) != 0 && (f.prev_input.buttons & net.SSF3_INPUT_LIGHT) == 0
	new_heavy := (input.buttons & net.SSF3_INPUT_HEAVY) != 0 && (f.prev_input.buttons & net.SSF3_INPUT_HEAVY) == 0
	new_secondary := (input.buttons & net.SSF3_INPUT_SECONDARY) != 0 && (f.prev_input.buttons & net.SSF3_INPUT_SECONDARY) == 0
	new_kick := (input.extra & net.SSF3_INPUT_KICK) != 0 && (f.prev_input.extra & net.SSF3_INPUT_KICK) == 0
	attack := net.SSF3_Attack.None
	if new_light && ssf3_off_special_match(f, .Light) {
		attack = .Special
	} else if new_heavy && ssf3_off_special_match(f, .Heavy) {
		attack = .Special
	} else if new_secondary && f.secondary_cd == 0 {
		attack = .Secondary
	} else if new_kick {
		attack = .Kick
	} else if new_heavy {
		attack = .Heavy
	} else if new_light {
		attack = .Light
	}
	if attack == .None do return false
	ssf3_off_begin_attack(o, i, attack)
	up_held := (input.dir & net.SSF3_INPUT_UP) != 0
	f.crouching = (input.dir & net.SSF3_INPUT_DOWN) != 0 && !up_held
	f.blocking = false
	return true
}

// Start one attack: applies any forward step / upward hop and starts the secondary
// cooldown. It never cancels the core movement: running, rolling, prone, jumping and
// the air jet all continue while the punch/power plays.
ssf3_off_begin_attack :: proc(o: ^Ssf3_Offline, i: int, attack: net.SSF3_Attack) {
	s := o
	f := &s.fighters[i]
	def := ssf3_off_attack_def(f.character, o.primary_power, o.secondary_power, attack)
	f.attack = attack
	f.attack_frame = 0
	f.attack_hit = false
	f.attack_spawned = false
	f.state = .Attack
	f.attack_dir = f32(-1.0) if f.facing_left else f32(1.0)
	if attack == .Secondary {
		f.secondary_cd = SSF3_OFF_SECONDARY_COOLDOWN
	}
	if o.arena.ready {
		sol := &o.arena.world.soldiers[sim.Soldier_Id(i)]
		if def.step != 0.0 {
			sol.body.pos.x = clamp(sol.body.pos.x + f.attack_dir * def.step, SSF3_OFF_STAGE_MIN, SSF3_OFF_STAGE_MAX)
			f.x = sol.body.pos.x
		}
		if def.hop_vy > 0.0 {
			hop := -def.hop_vy * 0.25
			if sol.body.velocity.y > hop do sol.body.velocity.y = hop
			if sol.body.on_ground {
				sol.body.on_ground = false
				f.grounded = false
			}
		}
	}
}

// The fighter's hand in stage units, so projectiles leave from the current gostek pose:
// standing/running/jumping use its hand height above the feet, crouched/prone/rolling
// hands are lower and closer, and the airborne height (y) is added on top.
ssf3_off_hand_pos :: proc(f: ^Ssf3_Off_Fighter, dir: f32) -> (x, y: f32) {
	height, forward := SSF3_OFF_HAND_HEIGHT, SSF3_OFF_HAND_FORWARD
	legs := res.Animation_Id(f.legs)
	#partial switch legs {
	case .Crouch, .Crouch_Run, .Crouch_Run_Back:
		height *= 0.62
		forward *= 0.85
	case .Prone, .Prone_Move, .Get_Up:
		height *= 0.32
		forward *= 1.2
	case .Roll, .Roll_Back:
		height *= 0.50
		forward *= 0.55
	}
	if f.state == .Prone {
		height *= 0.55
		forward *= 1.1
	}
	return f.x + dir * forward, f.y + height
}

ssf3_off_spawn_projectile :: proc(s: ^Ssf3_Offline, owner_idx: int, def: Ssf3_Off_Attack_Def) {
	f := &s.fighters[owner_idx]
	for i in 0 ..< SSF3_OFF_PROJECTILES_MAX {
		p := &s.projectiles[i]
		if p.active do continue
		dir := f32(-1.0) if f.facing_left else f32(1.0)
		p.active = true
		p.owner = u8(owner_idx)
		p.x, p.y = ssf3_off_hand_pos(f, dir)
		p.vx = dir * def.projectile_speed
		p.kind = u8(f.character)
		if f.attack == .Special {
			switch s.primary_power {
			case .Hadouken: p.kind = 0
			case .Yoga_Fire: p.kind = 3
			case .Shoryuken, .Electric_Thunder:
			}
		} else if f.attack == .Secondary && s.secondary_power == .Hadouken {
			p.kind = 1
		}
		p.damage = def.damage
		p.hitstun = def.hitstun
		p.blockstun = def.blockstun
		p.pushback = def.pushback
		return
	}
}

// Apply one hit from fighter `attacker` to fighter `target`: chip damage and blockstun
// when the target is blocking, otherwise full damage, hitstun, pushback and the combo
// counter. True when the target was hit (or blocked) and the attack is spent.
ssf3_off_apply_hit :: proc(o: ^Ssf3_Offline, attacker, target: int, damage: i32, hitstun, blockstun: int, pushback: f32) -> bool {
	s := o
	att := &s.fighters[attacker]
	tgt := &s.fighters[target]
	if tgt.state == .KO || tgt.health <= 0 do return false
	away := f32(1.0) if att.x <= tgt.x else f32(-1.0)
	push_target :: proc(o: ^Ssf3_Offline, target: int, away, pushback: f32) {
		if !o.arena.ready do return
		s := o
		sol := &o.arena.world.soldiers[sim.Soldier_Id(target)]
		ssf3_off_arena_cancel_action(o, target)
		sol.body.pos.x = clamp(sol.body.pos.x + away * pushback, SSF3_OFF_STAGE_MIN, SSF3_OFF_STAGE_MAX)
		sol.body.old_pos.x = sol.body.pos.x
		sol.body.velocity.x = 0
		s.fighters[target].x = sol.body.pos.x
		s.fighters[target].vx = 0
	}
	if tgt.blocking {
		chip := max(i32(1), (damage * SSF3_OFF_BLOCK_DAMAGE_PERCENT + 50) / 100)
		tgt.health = max(tgt.health - chip, 0)
		tgt.blockstun = blockstun
		tgt.hitstun = 0
		tgt.state = .Block
		tgt.attack = .None
		tgt.attack_frame = 0
		tgt.attack_hit = false
		tgt.attack_spawned = false
		tgt.attack_dir = 0
		tgt.vx = 0
		tgt.jetting = false
		tgt.crouching = false
		push_target(o, target, away, pushback * 0.6)
		att.combo = 0
		tgt.combo = 0
		if tgt.health <= 0 do tgt.state = .KO
		return true
	}
	// A clean hit: consecutive hits while the opponent is in hitstun build the combo.
	combo: u8 = 1
	if tgt.hitstun > 0 do combo = u8(min(int(tgt.combo) + 1, 255))
	att.combo = combo
	tgt.combo = combo
	tgt.health = max(tgt.health - damage, 0)
	tgt.hitstun = hitstun
	tgt.blockstun = 0
	tgt.blocking = false
	tgt.attack = .None
	tgt.attack_frame = 0
	tgt.attack_hit = false
	tgt.attack_spawned = false
	tgt.attack_dir = 0
	tgt.vx = 0
	tgt.jetting = false
	tgt.crouching = false
	tgt.state = .Hit
	push_target(o, target, away, pushback)
	if tgt.health <= 0 do tgt.state = .KO
	return true
}

ssf3_off_in_melee_range :: proc(att: ^Ssf3_Off_Fighter, tgt: ^Ssf3_Off_Fighter, def: Ssf3_Off_Attack_Def) -> bool {
	if tgt.state == .KO || tgt.health <= 0 do return false
	y0, y1 := tgt.hurt_y0, tgt.hurt_y1
	if y1 <= y0 {
		top := f32(180.0)
		if tgt.crouching || tgt.state == .Crouch do top = 108.0
		else if tgt.state == .Roll || tgt.state == .Prone do top = 68.0
		y0, y1 = tgt.y, tgt.y + top
	}
	dx := tgt.x - att.x
	if att.facing_left {
		if dx > 20.0 do return false
	} else {
		if dx < -20.0 do return false
	}
	if abs(dx) > def.range do return false
	center := att.y + def.hit_height
	if att.crouching && def.hit_height > 100.0 do center -= 45.0
	if y1 < center - def.hit_half_height || y0 > center + def.hit_half_height do return false
	return true
}

ssf3_off_projectile_hits :: proc(p: ^Ssf3_Off_Projectile, tgt: ^Ssf3_Off_Fighter) -> bool {
	if tgt.state == .KO || tgt.health <= 0 do return false
	y0, y1 := tgt.hurt_y0, tgt.hurt_y1
	if y1 <= y0 {
		top := f32(180.0)
		if tgt.crouching || tgt.state == .Crouch do top = 108.0
		else if tgt.state == .Roll || tgt.state == .Prone do top = 68.0
		y0, y1 = tgt.y, tgt.y + top
	}
	if abs(tgt.x - p.x) > SSF3_OFF_PROJECTILE_HALF_WIDTH do return false
	if p.y + SSF3_OFF_PROJECTILE_HALF_HEIGHT < y0 || p.y - SSF3_OFF_PROJECTILE_HALF_HEIGHT > y1 do return false
	return true
}


// The core physics world is built once per server, the first time SSF3 needs it.
ssf3_off_arena_ensure :: proc(o: ^Ssf3_Offline) -> bool {
	arena := &o.arena
	if arena.ready && arena.resources != nil && arena.resources.animations != nil do return true
	if o.resources == nil || o.resources.animations == nil do return false
	if !arena.ready {
		arena.polymap = res.map_flat_make(SSF3_OFF_ARENA_WIDTH, SSF3_OFF_ARENA_HEIGHT, SSF3_OFF_FLOOR_Y, SSF3_OFF_ARENA_JET_FUEL)
		gravity := sim.DEFAULT_GAME_SETTINGS.gravity * SSF3_OFF_GRAVITY_SCALE
		sim.world_init(&arena.world, &arena.polymap, gravity, seed = 0x53534633)
		arena.world.motion_scale = SSF3_OFF_MOTION_SCALE
		arena.world.jump_scale = SSF3_OFF_JUMP_SCALE
		arena.world.side_jump_scale = SSF3_OFF_SIDE_JUMP_SCALE
		arena.world.rules = {
			max_grenades = 0,
			rope         = false,
		}
		arena.ready = true
	}
	arena.resources = o.resources
	return true
}

ssf3_off_arena_destroy :: proc(o: ^Ssf3_Offline) {
	arena := &o.arena
	if arena.ready {
		res.map_destroy(&arena.polymap)
	}
	arena^ = {}
}

ssf3_off_core_height :: proc(sol: ^sim.Soldier) -> f32 {
	return max(0, SSF3_OFF_FLOOR_Y - (sol.body.pos.y + SSF3_OFF_BODY_FEET_OFFSET))
}

// Put fighter `i` back on its starting side: a fresh core soldier with zero jet fuel
// (the jet is a movement trigger only), alive, unarmed and remote (so its update never
// fires or plays weapon animations).
ssf3_off_arena_reset_fighter :: proc(o: ^Ssf3_Offline, i: int, x: f32, facing_left: bool) {
	if !ssf3_off_arena_ensure(o) do return
	arena := &o.arena
	id := sim.Soldier_Id(i)
	pos := utils.Vec2{x, SSF3_OFF_FLOOR_Y - SSF3_OFF_BODY_FEET_OFFSET}
	sim.soldier_spawn(&arena.world, arena.resources, id, sim.Respawn{
		target    = id,
		life      = 1,
		team      = .None,
		primary   = .Punch,
		secondary = .Punch,
		gear      = .Jets,
		pos       = pos,
	})
	sol := &arena.world.soldiers[id]
	sol.remote = true
	sol.body.pos = pos
	sol.body.old_pos = pos
	sol.body.velocity = {}
	sol.body.forces = {}
	sol.body.next_push = {}
	sol.body.direction = -1 if facing_left else 1
	sol.body.old_direction = sol.body.direction
	sol.body.on_ground = true
	sol.body.on_ground_last = true
	sol.body.on_ground_permanent = true
	sol.body.jet_fuel = arena.polymap.jet_fuel
	sol.controls.aim = {x + (f32(-1) if facing_left else f32(1)) * 100, pos.y - 8}
	sol.vitals.cease_fire = -1
}

ssf3_off_arena_reset :: proc(o: ^Ssf3_Offline) {
	if !ssf3_off_arena_ensure(o) do return
	o.arena.world.tick = 0
	ssf3_off_arena_reset_fighter(o, 0, SSF3_OFF_START_X_0, false)
	ssf3_off_arena_reset_fighter(o, 1, SSF3_OFF_START_X_1, true)
}

// Cancel whatever core locomotion is playing (roll, prone, get-up) so an SSF3 attack or
// hit can take over while keeping the soldier's position and vertical motion.
ssf3_off_arena_cancel_action :: proc(o: ^Ssf3_Offline, i: int) {
	arena := &o.arena
	if !arena.ready do return
	sol := &arena.world.soldiers[sim.Soldier_Id(i)]
	if !sol.active do return
	res.animation_switch(arena.resources.animations, &sol.pose.legs, .Stand)
	res.animation_switch(arena.resources.animations, &sol.pose.body, .Stand)
	sol.controls.stance = .Stand
	sol.body.velocity.x = 0
	sol.body.forces.x = 0
}

// Tests and old helpers still edit the fighter's x/y/vx/vy directly. When they do, move
// the core soldier to match before its step; during normal play the values are equal (the
// simulation mirrors core into the frame every tick).
ssf3_off_arena_sync_to_core :: proc(o: ^Ssf3_Offline, i: int) {
	arena := &o.arena
	if !arena.ready do return
	f := &o.fighters[i]
	sol := &arena.world.soldiers[sim.Soldier_Id(i)]
	if !sol.active do return
	if abs(f.x - sol.body.pos.x) > 0.001 {
		sol.body.pos.x = f.x
		sol.body.old_pos.x = f.x
	}
	h := ssf3_off_core_height(sol)
	if abs(f.y - h) > 0.2 {
		sol.body.pos.y = SSF3_OFF_FLOOR_Y - SSF3_OFF_BODY_FEET_OFFSET - f.y
		sol.body.old_pos.y = sol.body.pos.y
		sol.body.on_ground = f.y <= 0.001
	}
	if abs(f.vx - sol.body.velocity.x) > 0.001 {
		sol.body.velocity.x = f.vx
	}
	if abs(f.vy + sol.body.velocity.y) > 0.001 {
		sol.body.velocity.y = -f.vy
	}
}

// Step one soldier with the real Soldat state machines. `buttons` is the movement input
// (Left/Right/Jump/Crouch/Prone/Jet) after the SSF3 layer's attack/hit/block lockouts.
ssf3_off_arena_step :: proc(o: ^Ssf3_Offline, i: int, buttons: sim.Buttons, facing_left: bool) -> (jetting: bool) {
	arena := &o.arena
	if !arena.ready do return false
	sol := &arena.world.soldiers[sim.Soldier_Id(i)]
	if !sol.active do return false
	dir: f32 = -1 if facing_left else 1
	// The SSF3 facing (auto-facing or mouse aim) is the aim direction for this tick; set it
	// before the state machine so entering prone records the matching old_direction.
	sol.body.direction = -1 if facing_left else 1
	aim := utils.Vec2{sol.body.pos.x + dir * 100, sol.body.pos.y - 8}
	command := sim.Command{buttons = buttons, aim = aim, sequence = o.arena.world.tick}
	fuel_before := sol.body.jet_fuel
	out: sim.Tick_Output
	sim.soldier_update(&arena.world, arena.resources, sim.Soldier_Id(i), command, nil, &out)
	// On the flat floor the core collision can leave the feet a hair above the ground
	// and clear on_ground for a tick; stabilize that so Soldat's own locomotion checks
	// (roll, jump, crouch) see a solid floor. Airborne poses (jump/fall) and a lifted
	// superman are above this tiny threshold and are left alone.
	h := ssf3_off_core_height(sol)
	legs := sol.pose.legs.id
	airborne_pose := legs == .Jump || legs == .Jump_Side || legs == .Fall
	if !airborne_pose && h < 0.08 {
		sol.body.pos.y = SSF3_OFF_FLOOR_Y - SSF3_OFF_BODY_FEET_OFFSET
		sol.body.old_pos.y = sol.body.pos.y
		sol.body.velocity.y = 0
		sol.body.on_ground = true
		sol.body.on_ground_last = true
		sol.body.on_ground_permanent = true
	}
	fuel_after := sol.body.jet_fuel
	backflip := sol.pose.legs.id == .Roll_Back || sol.pose.body.id == .Roll_Back
	return (.Jet in buttons) && (fuel_after < fuel_before || backflip)
}

// Copy the core soldier's physics and animation state into the wire-facing fighter.
ssf3_off_arena_mirror :: proc(o: ^Ssf3_Offline, i: int, jetting: bool) {
	arena := &o.arena
	if !arena.ready do return
	f := &o.fighters[i]
	sol := &arena.world.soldiers[sim.Soldier_Id(i)]
	if !sol.active do return
	f.x = sol.body.pos.x
	h := ssf3_off_core_height(sol)
	// The core collision leaves sub-pixel jitter around the floor; treat the soldier as
	// grounded while any of the ground flags or last tick says so, and snap tiny heights.
	grounded := sol.body.on_ground || sol.body.on_ground_last || sol.body.on_ground_permanent
	if grounded && h < 0.25 do h = 0
	if h > 0.5 do grounded = false
	f.y = h
	f.vx = sol.body.velocity.x
	f.vy = -sol.body.velocity.y
	f.grounded = grounded
	f.facing_left = sol.body.direction < 0
	f.jetting = jetting
	f.crouching = sol.controls.stance == .Crouch
	max_fuel := f32(max(arena.polymap.jet_fuel, 1))
	f.fuel = u8(clamp(i32(f32(sol.body.jet_fuel) * 100 / max_fuel + 0.5), 0, 100))
	f.legs = u8(sol.pose.legs.id)
	f.legs_frame = u8(clamp(sol.pose.legs.frame, 1, 255))
	f.body_anim = u8(sol.pose.body.id)
	f.body_frame = u8(clamp(sol.pose.body.frame, 1, 255))
	ssf3_off_update_hurtbox(o, i)
}

// The core gostek's pose box for this tick (stage coordinates); see the server's
// ssf3_arena_update_hurtbox. Jumps raise it and crouching/rolling/prone lower it.
ssf3_off_update_hurtbox :: proc(o: ^Ssf3_Offline, i: int) {
	arena := &o.arena
	f := &o.fighters[i]
	sol := &arena.world.soldiers[sim.Soldier_Id(i)]
	if !sol.active {
		f.hurt_x0, f.hurt_x1 = f.x - 14.0, f.x + 14.0
		f.hurt_y0, f.hurt_y1 = f.y, f.y + 180.0
		return
	}
	joints := sim.soldier_pose(arena.resources.animations, sol, sol.body.pos)
	points := [12]int{0, 1, 2, 3, 4, 5, 8, 9, 10, 11, 16, 17}
	min_x, max_x := f32(1e9), f32(-1e9)
	min_y, max_y := f32(1e9), f32(-1e9)
	for k in points {
		p := joints[k]
		if p.x < min_x do min_x = p.x
		if p.x > max_x do max_x = p.x
		if p.y < min_y do min_y = p.y
		if p.y > max_y do max_y = p.y
	}
	f.hurt_x0 = f.x + (min_x - sol.body.pos.x) * SSF3_OFF_CORE_X_SCALE - SSF3_OFF_HURT_PAD
	f.hurt_x1 = f.x + (max_x - sol.body.pos.x) * SSF3_OFF_CORE_X_SCALE + SSF3_OFF_HURT_PAD
	f.hurt_y0 = f.y
	f.hurt_y1 = f.y + (max_y - min_y) * SSF3_OFF_CORE_Y_SCALE + SSF3_OFF_HURT_PAD
}

// Movement state from the core legs animation, used until an SSF3 overlay state (attack,
// hit, block, KO) replaces it.
ssf3_off_arena_state :: proc(sol: ^sim.Soldier, grounded: bool) -> net.SSF3_Fighter_State {
	legs := sol.pose.legs.id
	#partial switch legs {
	case .Roll, .Roll_Back:
		return .Roll
	case .Prone, .Prone_Move, .Get_Up:
		return .Prone
	case .Crouch, .Crouch_Run, .Crouch_Run_Back:
		return .Crouch
	case .Jump, .Jump_Side, .Fall:
		return .Jump
	case .Run, .Run_Back:
		return .Walk if grounded else .Jump
	case .Stand:
		return .Idle if grounded else .Jump
	}
	return .Idle if grounded else .Jump
}

ssf3_offline_step :: proc(o: ^Ssf3_Offline) {
	s := o
	if s.phase != .Fighting do return

	// Round clock. Practice has no round clock: the timer is held at its full value.
	if s.practice {
		s.timer = u16(SSF3_OFF_ROUND_SECONDS * sim.TICK_RATE)
	} else if s.timer > 0 {
		s.timer -= 1
	}

	// Stuns and the secondary cooldown count down; a hitstun ending
	// resets the combo on both frames.
	for i in 0 ..< 2 {
		f := &s.fighters[i]
		if f.secondary_cd > 0 do f.secondary_cd -= 1
		if f.hitstun > 0 {
			f.hitstun -= 1
			if f.hitstun == 0 {
				s.fighters[0].combo = 0
				s.fighters[1].combo = 0
				if f.state == .Hit do f.state = .Idle
			}
		}
		if f.blockstun > 0 {
			f.blockstun -= 1
			if f.blockstun == 0 && f.state == .Block && (f.input.buttons & net.SSF3_INPUT_BLOCK) == 0 {
				f.state = .Idle
			}
		}
	}

	// Auto-facing: each fighter turns toward the other, unless the mouse aim sent exactly
	// one aim bit (SSF3_OFF_INPUT_AIM_LEFT/RIGHT in dir); that overrides the facing. The aim
	// bits are ignored by movement and the direction-symbol/special history, which only
	// read the low four bits.
	for i in 0 ..< 2 {
		f := &s.fighters[i]
		other := 1 - i
		aim_left := (f.input.dir & net.SSF3_INPUT_AIM_LEFT) != 0
		aim_right := (f.input.dir & net.SSF3_INPUT_AIM_RIGHT) != 0
		if aim_left != aim_right {
			f.facing_left = aim_left
			continue
		}
		if s.fighters[other].x < f.x {
			f.facing_left = true
		} else if s.fighters[other].x > f.x {
			f.facing_left = false
		}
	}

	// Per-fighter input, attack starts and the real Soldat movement step. SSF3's own
	// attacks, hits, blocks and KO sit on top of the core soldier: hit/blockstun and KO
	// briefly lock movement, but punches and powers can start and play while running,
	// rolling, prone or airborne, and never cancel the core movement.
	for i in 0 ..< 2 {
		f := &s.fighters[i]
		input := f.input
		sym := ssf3_off_dir_symbol(f, input.dir)
		ssf3_off_push_input(f, sym)
		f.blocking = false

		// New presses this tick, and the held directions.
		new_light := (input.buttons & net.SSF3_INPUT_LIGHT) != 0 && (f.prev_input.buttons & net.SSF3_INPUT_LIGHT) == 0
		new_heavy := (input.buttons & net.SSF3_INPUT_HEAVY) != 0 && (f.prev_input.buttons & net.SSF3_INPUT_HEAVY) == 0
		new_secondary := (input.buttons & net.SSF3_INPUT_SECONDARY) != 0 && (f.prev_input.buttons & net.SSF3_INPUT_SECONDARY) == 0
		new_kick := (input.extra & net.SSF3_INPUT_KICK) != 0 && (f.prev_input.extra & net.SSF3_INPUT_KICK) == 0
		new_prone := (input.extra & net.SSF3_INPUT_PRONE) != 0 && (f.prev_input.extra & net.SSF3_INPUT_PRONE) == 0
		dir_x: f32 = 0.0
		if (input.dir & net.SSF3_INPUT_LEFT) != 0 && (input.dir & net.SSF3_INPUT_RIGHT) == 0 {
			dir_x = -1.0
		} else if (input.dir & net.SSF3_INPUT_RIGHT) != 0 && (input.dir & net.SSF3_INPUT_LEFT) == 0 {
			dir_x = 1.0
		}
		facing_dir: f32 = -1.0 if f.facing_left else 1.0

		if !ssf3_off_arena_ensure(o) {
			f.prev_input = input
			continue
		}
		ssf3_off_arena_sync_to_core(o, i)
		core_sol := &o.arena.world.soldiers[sim.Soldier_Id(i)]
		was_backflip := f.legs == u8(res.Animation_Id.Roll_Back) || f.body_anim == u8(res.Animation_Id.Roll_Back)

		buttons := sim.Buttons{}
		handled := false
		locked_state := net.SSF3_Fighter_State.Idle

		if f.state == .KO {
			handled, locked_state = true, .KO
		} else if f.hitstun > 0 {
			handled, locked_state = true, .Hit
		} else if f.blockstun > 0 {
			handled, locked_state, f.blocking = true, .Block, true
		} else {
			// Advance the attack in progress, ending it after startup+active+recovery.
			if f.attack != .None {
				f.attack_frame += 1
				def := ssf3_off_attack_def(f.character, o.primary_power, o.secondary_power, f.attack)
				total := def.startup + def.active + def.recovery
				if f.attack_frame >= total {
					f.attack = .None
					f.attack_frame = 0
					f.attack_hit = false
					f.attack_spawned = false
					f.attack_dir = 0.0
				} else if def.advance != 0.0 && f.attack_frame < def.startup + def.active {
					sol := &o.arena.world.soldiers[sim.Soldier_Id(i)]
					sol.body.pos.x = clamp(sol.body.pos.x + f.attack_dir * def.advance, SSF3_OFF_STAGE_MIN, SSF3_OFF_STAGE_MAX)
					sol.body.old_pos.x = sol.body.pos.x
					f.x = sol.body.pos.x
				}
			}

			// Blocking still needs a free, grounded, standing/walking/crouching fighter.
			grounded_free := f.grounded && (f.state == .Idle || f.state == .Walk || f.state == .Crouch)
			if f.attack == .None && grounded_free && (input.buttons & net.SSF3_INPUT_BLOCK) != 0 {
				f.blocking = true
				handled, locked_state = true, .Block
			} else {
				// Any new attack may start from any movement state: running, rolling, prone
				// or airborne. Movement buttons keep going to the core soldier either way.
				if f.attack == .None && (new_light || new_heavy || new_secondary || new_kick) {
					ssf3_off_try_start_attack(o, i)
				}
				if f.attack != .None {
					f.blocking = false
					handled, locked_state = true, .Attack
				}
				buttons = ssf3_off_move_buttons(input, new_prone)
			}
		}
		core_jetting := ssf3_off_arena_step(o, i, buttons, f.facing_left)
		now_backflip := core_sol.pose.legs.id == .Roll_Back || core_sol.pose.body.id == .Roll_Back
		if now_backflip && !was_backflip && f.state != .KO && f.hitstun == 0 && f.blockstun == 0 {
			boost_dir := dir_x if dir_x != 0.0 else -facing_dir
			core_sol.body.velocity.x = boost_dir * SSF3_OFF_JET_BOOST_SPEED
		}
		jetting := core_jetting
		ssf3_off_arena_mirror(o, i, jetting)
		if handled {
			f.state = locked_state
			f.blocking = locked_state == .Block
		} else {
			sol := &o.arena.world.soldiers[sim.Soldier_Id(i)]
			f.state = ssf3_off_arena_state(sol, f.grounded)
			f.blocking = false
		}
		f.prev_input = input
	}
	if o.arena.ready do o.arena.world.tick += 1

	// Active melee attacks and projectile spawns.
	for i in 0 ..< 2 {
		f := &s.fighters[i]
		if f.attack == .None || f.attack_frame == 0 do continue
		def := ssf3_off_attack_def(f.character, o.primary_power, o.secondary_power, f.attack)
		if f.attack_frame < def.startup || f.attack_frame >= def.startup + def.active do continue
		if def.projectile {
			if !f.attack_spawned {
				f.attack_spawned = true
				ssf3_off_spawn_projectile(s, i, def)
			}
			continue
		}
		if f.attack_hit do continue
		tgt := &s.fighters[1 - i]
		if ssf3_off_in_melee_range(f, tgt, def) {
			if ssf3_off_apply_hit(o, i, 1 - i, def.damage, def.hitstun, def.blockstun, def.pushback) {
				f.attack_hit = true
			}
		}
	}

	// Projectiles move and hit.
	for i in 0 ..< SSF3_OFF_PROJECTILES_MAX {
		p := &s.projectiles[i]
		if !p.active do continue
		p.x += p.vx
		if p.x < -60.0 || p.x > SSF3_OFF_STAGE_MAX + 60.0 {
			p.active = false
			continue
		}
		tgt := &s.fighters[1 - int(p.owner)]
		if ssf3_off_projectile_hits(p, tgt) {
			if ssf3_off_apply_hit(o, int(p.owner), 1 - int(p.owner), p.damage, p.hitstun, p.blockstun, p.pushback) {
				p.active = false
			}
		}
	}

	// Continuous practice: a KO resets both fighters at once and Fighting carries on;
	// no round win, no Round_End/Match_End, no result or rating, timer back to full.
	if s.fighters[0].health <= 0 || s.fighters[1].health <= 0 {
		ssf3_off_reset_round_state(s)
		ssf3_off_arena_reset(o)
		s.round = 1
		s.champion_rounds = 0
		s.challenger_rounds = 0
		s.total_health = {0, 0}
		s.timer = u16(SSF3_OFF_ROUND_SECONDS * sim.TICK_RATE)
		s.state_dirty = true
	}
}

// ── Offline practice lifecycle ────────────────────────────────────────────────────

ssf3_off_reset_round_state :: proc(s: ^Ssf3_Offline) {
	for i in 0 ..< 2 {
		f := &s.fighters[i]
		f.x = SSF3_OFF_START_X_0 if i == 0 else SSF3_OFF_START_X_1
		f.y = 0.0
		f.vx = 0.0
		f.vy = 0.0
		f.facing_left = i == 1
		f.health = SSF3_OFF_START_HEALTH
		f.state = .Idle
		f.attack = .None
		f.attack_frame = 0
		f.attack_hit = false
		f.attack_spawned = false
		f.hitstun = 0
		f.blockstun = 0
		f.blocking = false
		f.grounded = true
		f.crouching = false
		f.jetting = false
		f.fuel = 0
		f.legs = 0
		f.legs_frame = 1
		f.body_anim = 0
		f.body_frame = 1
		f.attack_dir = 0.0
		f.secondary_cd = 0
		f.combo = 0
		f.input = {}
		f.prev_input = {}
		f.hist_len = 0
	}
	s.projectiles = {}
}

// Changing fighter during practice: keep the fighter's position/health, drop transient
// state and let the live core soldier get back up.
ssf3_offline_pick_fighter :: proc(o: ^Ssf3_Offline, fighter: net.SSF3_Fighter) {
	if !o.active || int(fighter) >= SSF3_OFF_FIGHTER_COUNT do return
	if o.selected == fighter do return
	o.selected = fighter
	o.champion.fighter = fighter
	o.fighters[0].character = fighter
	f := &o.fighters[0]
	f.state = .Idle
	f.attack = .None
	f.attack_frame = 0
	f.attack_hit = false
	f.attack_spawned = false
	f.attack_dir = 0.0
	f.hitstun = 0
	f.blockstun = 0
	f.blocking = false
	f.crouching = false
	f.secondary_cd = 0
	f.vx = 0.0
	f.vy = 0.0
	f.y = 0.0
	f.grounded = true
	f.combo = 0
	f.input = {}
	f.prev_input = {}
	f.hist_len = 0
	o.fighters[1].combo = 0
	o.projectiles = {}
	ssf3_off_arena_cancel_action(o, 0)
	if o.arena.ready {
		sol := &o.arena.world.soldiers[0]
		sol.body.pos.y = SSF3_OFF_FLOOR_Y - SSF3_OFF_BODY_FEET_OFFSET
		sol.body.old_pos.y = sol.body.pos.y
		sol.body.velocity = {}
		sol.body.forces = {}
		sol.body.on_ground = true
		sol.body.on_ground_last = true
		sol.body.on_ground_permanent = true
	}
	o.state = ssf3_offline_state_of(o)
	o.frame = ssf3_offline_frame_of(o)
	o.frame_known = true
}

ssf3_offline_state_of :: proc(o: ^Ssf3_Offline) -> net.Msg_SSF3_State {
	m: net.Msg_SSF3_State
	m.active = o.active
	m.phase = o.phase
	m.practice = true
	m.round = 1
	m.queue_count = 0
	m.champion = o.champion
	m.challenger = o.challenger
	m.winner_slot = net.SSF3_NO_SLOT
	return m
}

ssf3_offline_frame_timer :: proc(f: ^Ssf3_Off_Fighter) -> u16 {
	switch f.state {
	case .Attack: return u16(clamp(f.attack_frame, 0, 65535))
	case .Hit:    return u16(clamp(f.hitstun, 0, 65535))
	case .Block:  return u16(clamp(f.blockstun, 0, 65535))
	case .Idle, .Walk, .Jump, .Crouch, .KO, .Prone, .Roll, .Cannon:
	}
	return 0
}

ssf3_offline_frame_of :: proc(o: ^Ssf3_Offline) -> net.Msg_SSF3_Frame {
	m: net.Msg_SSF3_Frame
	m.phase = o.phase
	m.round = 1
	m.timer_ticks = o.timer
	for i in 0 ..< 2 {
		f := &o.fighters[i]
		e := &m.fighters[i]
		e.slot = f.slot
		e.character = f.character
		e.x = f.x
		e.y = f.y
		e.facing_left = f.facing_left
		e.health = u16(clamp(f.health, 0, 65535))
		e.state = f.state
		e.attack = f.attack
		e.timer = ssf3_offline_frame_timer(f)
		e.hitstun = u16(clamp(f.hitstun, 0, 65535))
		e.blocking = f.blocking
		e.combo = f.combo
		e.secondary_cd = u16(clamp(f.secondary_cd, 0, 65535))
		e.jetting = f.jetting
		e.fuel = f.fuel
		e.legs = f.legs
		e.legs_frame = f.legs_frame
		e.body = f.body_anim
		e.body_frame = f.body_frame
		e.primary_power = o.primary_power
		e.secondary_power = o.secondary_power
	}
	for i in 0 ..< SSF3_OFF_PROJECTILES_MAX {
		p := &o.projectiles[i]
		e := &m.projectiles[i]
		e.active = p.active
		e.owner = p.owner
		e.x = p.x
		e.y = p.y
		e.kind = p.kind
	}
	return m
}

ssf3_offline_start :: proc(o: ^Ssf3_Offline, resources: ^sim.Resources, player_name: string, fighter: net.SSF3_Fighter) -> bool {
	if resources == nil || resources.animations == nil do return false
	o.resources = resources
	if !ssf3_off_arena_ensure(o) do return false
	chosen := fighter
	if int(chosen) >= SSF3_OFF_FIGHTER_COUNT do chosen = .Ryu
	o.active = true
	o.practice = true
	o.primary_power = online.ssf3_offline_primary_pick()
	o.secondary_power = online.ssf3_offline_secondary_pick()
	o.phase = .Fighting
	o.round = 1
	o.timer = u16(SSF3_OFF_ROUND_SECONDS * sim.TICK_RATE)
	o.champion = {slot = 0, fighter = chosen}
	utils.short_string_set(&o.champion.name, player_name)
	o.challenger = {slot = net.SSF3_NO_SLOT, fighter = .Ryu}
	utils.short_string_set(&o.challenger.name, SSF3_OFF_DUMMY_NAME)
	o.selected = chosen
	o.fighters[0].slot = 0
	o.fighters[0].character = chosen
	o.fighters[1].slot = net.SSF3_NO_SLOT
	o.fighters[1].character = .Ryu
	ssf3_off_reset_round_state(o)
	ssf3_off_arena_reset(o)
	o.state = ssf3_offline_state_of(o)
	o.frame = ssf3_offline_frame_of(o)
	o.frame_known = true
	o.input = {}
	return true
}

ssf3_offline_destroy :: proc(o: ^Ssf3_Offline) {
	if o.arena.ready {
		res.map_destroy(&o.arena.polymap)
	}
	o^ = {}
}

// One offline training tick: read the same SSF3 keybinds as online, step the local
// practice simulation, and publish the frame/state the shared overlay draws.
ssf3_offline_tick :: proc(match: ^Match) {
	o := &match.ssf3_offline
	if !o.active do return
	input: net.Msg_SSF3_Input
	if !match.in_settings && .Escape not_in match.hud.menus.open && !prompt_up(match) && !match.input.clicked {
		dir, buttons, extra := ssf3_read_keys(match)
		input = {dir = dir, buttons = buttons, extra = extra}
	}
	o.fighters[0].input = input
	o.fighters[1].input = {}
	ssf3_offline_step(o)
	o.frame = ssf3_offline_frame_of(o)
	o.frame_known = true
	o.state = ssf3_offline_state_of(o)
}
