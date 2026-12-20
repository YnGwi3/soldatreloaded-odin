package match

import "core:container/small_array"
import "core:log"
import "core:math"
import "core:time"

import sim "../../../core/game"
import net "../../../core/network"
import res "../../../core/resources"
import "../../../core/utils"

// Offline Super Soldat Mates practice: a local arena on one of the six real fight maps,
// picked at random. It runs the same core world as the online arena: normal movement,
// 0.75% jet fuel, starting parachutes and floor weapons, weapons falling about every 5.7 seconds,
// the Berserk/Predator
// kits every thirty seconds, and one to three simple AI bots that fight the player and
// each other.

SSF3_OFF_ROUND_SECONDS :: sim.FIGHT_ROUND_SECONDS
SSF3_OFF_START_HEALTH :: 100
SSF3_OFF_FIGHTERS :: 4 // the player and up to three bots
SSF3_OFF_BOT_NAMES := [3]string{"Bot 1", "Bot 2", "Bot 3"}

@(private = "file")
ssf3_off_sfx_add :: proc(o: ^Ssf3_Offline, kind: net.SSF3_Sfx_Kind, weapon: res.Weapon, pos: utils.Vec2, owner := u8(net.SSF3_NO_SLOT), victim := u8(net.SSF3_NO_SLOT)) {
	if kind == .None || o.sfx_count >= net.SSF3_SFX_MAX do return
	o.sfx[o.sfx_count] = {kind = kind, weapon = weapon, owner = owner, victim = victim, x = pos.x, y = pos.y}
	o.sfx_count += 1
}

Ssf3_Off_Fighter :: struct {
	active:        bool,
	slot:          u8,
	x, y:          f32, // world coordinates on the map
	vx, vy:        f32,
	facing_left:   bool,
	health:        i32,
	state:         net.SSF3_Fighter_State,
	grounded:      bool,
	crouching:     bool,
	jetting:       bool,
	fuel:          u8,
	legs:          u8,
	legs_frame:    u8,
	body_anim:     u8,
	body_frame:    u8,
	weapon:        res.Weapon,
	ammo:          u16,
	aim_x, aim_y:  f32,
	berserk_ticks: int,
	predator_ticks: int,
	lives:         u8,
	kills:         i32,
	points:        i32,
	damage_taken:  i32,
	shield_ticks:  int,
	shield_cd:     int,
	respawn_ticks: int,
	death_health:  i32,
	death_part:    u8,
	death_vx:      f32,
	death_vy:      f32,
	parachute:     bool,
	input:         net.Msg_SSF3_Input,
	prev_input:    net.Msg_SSF3_Input,
}

Ssf3_Off_Kit_Drop :: struct {
	active:  bool,
	kind:    sim.Fight_Kit_Kind,
	x, y:    f32,
	vy:      f32,
	resting: bool,
	timeout: int,
}

Ssf3_Off_Arena :: struct {
	polymap:   res.Poly_Map,
	world:     sim.World,
	ready:     bool,
	resources: ^sim.Resources,
	spawns:    [SSF3_OFF_FIGHTERS]utils.Vec2,
	map_name:  net.Map_Name,
	authority: sim.Authority,
	output:    sim.Tick_Output,
	ground_y:  f32,
}

Ssf3_Offline :: struct {
	active:       bool,
	phase:        net.SSF3_Phase,
	practice:     bool,
	round:        int,
	map_name:     net.Map_Name,
	champion:     net.SSF3_Player,
	challenger:   net.SSF3_Player,
	fighters:     [SSF3_OFF_FIGHTERS]Ssf3_Off_Fighter,
	bot_count:    int, // 1..3 bots in practice
	timer:        u16,
	arena:        Ssf3_Off_Arena,
	resources:    ^sim.Resources,
	state:        net.Msg_SSF3_State,
	frame:        net.Msg_SSF3_Frame,
	frame_known:  bool,
	selected:     net.SSF3_Fighter,
	input:        net.Msg_SSF3_Input,
	kit_drops:    [net.SSF3_KIT_DROPS_MAX]Ssf3_Off_Kit_Drop,
	kit_cycle:    int,
	weapon_drop_timer: int,
	kit_drop_timer: int,
	sfx:               [net.SSF3_SFX_MAX]net.SSF3_Sfx,
	sfx_count:         int,
	sfx_serial:        u32,
	sim_accum:         int, // fractional simulation steps (now 1 step per 60Hz tick)
	kill_streak:       [SSF3_OFF_FIGHTERS]u8,
	kill_streak_tick:  [SSF3_OFF_FIGHTERS]u32,
	damage_by:         [SSF3_OFF_FIGHTERS][SSF3_OFF_FIGHTERS]i32, // [victim][attacker] this life
}

@(private = "file")
ssf3_off_pick_spawns :: proc(polymap: ^res.Poly_Map, spawns: ^[SSF3_OFF_FIGHTERS]utils.Vec2) {
	found: [2]bool
	for sp in polymap.spawnpoints {
		if !sp.active do continue
		if sp.kind == .Alpha && !found[0] {
			spawns[0], found[0] = sp.pos, true
		} else if sp.kind == .Bravo && !found[1] {
			spawns[1], found[1] = sp.pos, true
		}
	}
	for sp in polymap.spawnpoints {
		if !sp.active || sp.kind == .Alpha_Flag || sp.kind == .Bravo_Flag || sp.kind == .Yellow_Flag do continue
		if int(sp.kind) >= int(res.Spawn_Kind.Grenade_Kit) do continue
		if !found[0] {
			spawns[0], found[0] = sp.pos, true
		} else if !found[1] && sp.pos != spawns[0] {
			spawns[1], found[1] = sp.pos, true
		}
	}
	if !found[0] do spawns[0] = {-50 * sim.FIGHT_MAP_SCALE, 0}
	if !found[1] do spawns[1] = {50 * sim.FIGHT_MAP_SCALE, 0}
	for i in 2 ..< SSF3_OFF_FIGHTERS {
		spawns[i] = spawns[i % 2] + {f32(i - 1) * 22, 0}
	}
}

@(private = "file")
ssf3_off_rules :: proc() -> sim.Rules {
	return {
		max_grenades = 0,
		rope         = false,
		downroll     = true,
		fight_weapons = true,
		fight_flat_damage = true,
		hitbox_scale = sim.FIGHT_GOSTEK_SCALE,
		jet_cap_scale = sim.FIGHT_JET_SCALE,
		soldier_gravity_scale = sim.FIGHT_SOLDIER_GRAVITY_SCALE,
	}
}

@(private = "file")
ssf3_off_arena_ensure :: proc(o: ^Ssf3_Offline) -> bool {
	arena := &o.arena
	map_name := utils.short_string_text(&o.map_name)
	if map_name == "" do map_name = sim.FIGHT_MAPS[0].name
	if o.resources == nil || o.resources.animations == nil do return false
	if arena.ready && utils.short_string_text(&arena.map_name) == map_name {
		arena.resources = o.resources
		return true
	}
	if arena.ready {
		res.map_destroy(&arena.polymap)
		arena.polymap = {}
		arena.ready = false
	}
	polymap, loaded := res.map_load(sim.DATA_DIR, map_name)
	if !loaded {
		log.errorf("Super Soldat Mates: cannot load the map %s", map_name)
		return false
	}
	res.map_scale(&polymap, sim.FIGHT_MAP_SCALE)
	arena.polymap = polymap
	gravity := sim.DEFAULT_GAME_SETTINGS.gravity
	sim.world_init(&arena.world, &arena.polymap, gravity, seed = 0x53534633)
	arena.world.rules = ssf3_off_rules()
	arena.authority = {}
	arena.output = {}
	if info, known := sim.fight_map_by_name(map_name); known {
		for i in 0 ..< SSF3_OFF_FIGHTERS do arena.spawns[i] = info.starts[i] * sim.FIGHT_MAP_SCALE
	} else {
		ssf3_off_pick_spawns(&arena.polymap, &arena.spawns)
	}
	utils.short_string_set(&arena.map_name, map_name)
	arena.resources = o.resources
	arena.ready = true
	return true
}

ssf3_off_arena_destroy :: proc(o: ^Ssf3_Offline) {
	arena := &o.arena
	if arena.ready do res.map_destroy(&arena.polymap)
	arena^ = {}
}

@(private = "file")
ssf3_off_arena_reset_fighter :: proc(o: ^Ssf3_Offline, i: int) {
	if !ssf3_off_arena_ensure(o) do return
	arena := &o.arena
	id := sim.Soldier_Id(i)
	pos := arena.spawns[i]
	facing: i8 = 1 if i % 2 == 0 else -1
	team := sim.fight_team(i)
	sim.soldier_spawn(&arena.world, arena.resources, id, sim.Respawn{
		target    = id,
		life      = 1,
		team      = team,
		primary   = .Punch,
		secondary = .Punch,
		gear      = .Jets,
		pos       = pos,
	})
	sol := &arena.world.soldiers[id]
	sol.remote = false
	sol.vitals.health = SSF3_OFF_START_HEALTH
	sol.vitals.cease_fire = -1
	sol.antics.idle_time = 1000 * 1000
	sol.body.pos = pos
	sol.body.old_pos = pos
	sol.body.velocity = {}
	sol.body.forces = {}
	sol.body.next_push = {}
	sol.body.direction = facing
	sol.body.old_direction = facing
	sol.controls.aim = {pos.x + f32(facing) * 100, pos.y - 8}
	settle: sim.Tick_Output
	for _ in 0 ..< 120 {
		sim.soldier_update(&arena.world, arena.resources, id, sim.Command{aim = sol.controls.aim}, nil, &settle)
		if sol.body.on_ground do break
	}
}

// A stock loss: descend from the sky over the centre of the map under a core
// parachute. The 5s spawn shield is set by the caller.
@(private = "file")
ssf3_off_respawn_fighter :: proc(o: ^Ssf3_Offline, i: int) {
	arena := &o.arena
	id := sim.Soldier_Id(i)
	min_x, max_x := arena.spawns[0].x, arena.spawns[0].x
	top_y := arena.spawns[0].y
	for pos in arena.spawns {
		min_x = min(min_x, pos.x)
		max_x = max(max_x, pos.x)
		top_y = min(top_y, pos.y)
	}
	// Respawn near the living fighters, a short fall above them, so the camera and zoom
	// do not jump across the map when a stock comes back.
	live_x, live_y, live_count := f32(0), f32(0), 0
	for j in 0 ..< SSF3_OFF_FIGHTERS {
		if j == i do continue
		other := &o.fighters[j]
		if !other.active || other.health <= 0 || other.respawn_ticks > 0 do continue
		live_x += other.x
		live_y += other.y
		live_count += 1
	}
	center_x := (min_x + max_x) * 0.5
	base_y := arena.ground_y if arena.ground_y != 0 else top_y
	if live_count > 0 {
		center_x = live_x / f32(live_count)
		base_y = min(live_y / f32(live_count), base_y)
	}
	center_x = clamp(center_x, min_x + 20, max_x - 20)
	x := clamp(center_x + (sim.rng_float(&arena.world.rng) * 2 - 1) * 45, min_x + 20, max_x - 20)
	pos := sim.fight_respawn_clear(&arena.polymap, {x, base_y - sim.FIGHT_RESPAWN_ABOVE}, min_x, max_x)
	x = pos.x
	center_x = (min_x + max_x) * 0.5
	facing: i8 = -1 if x > center_x else 1
	sim.soldier_spawn(&arena.world, arena.resources, id, sim.Respawn{
		target    = id,
		life      = 1,
		team      = sim.fight_team(i),
		primary   = .Punch,
		secondary = .Punch,
		gear      = .Jets,
		pos       = pos,
	})
	sol := &arena.world.soldiers[id]
	sol.remote = false
	sol.vitals.health = SSF3_OFF_START_HEALTH
	sol.vitals.cease_fire = -1
	sol.antics.idle_time = 1000 * 1000
	sol.body.pos = pos
	sol.body.old_pos = pos
	sol.body.velocity = {}
	sol.body.forces = {}
	sol.body.next_push = {}
	sol.body.direction = facing
	sol.body.old_direction = facing
	sol.controls.aim = {pos.x + f32(facing) * 100, pos.y - 8}
	sim.parachute_attach(&arena.world, arena.resources, id)
}

@(private = "file")
ssf3_off_initial_fighter :: proc(o: ^Ssf3_Offline, i: int) {
	arena := &o.arena
	min_x, max_x := arena.spawns[0].x, arena.spawns[0].x
	for pos in arena.spawns {
		min_x, max_x = min(min_x, pos.x), max(max_x, pos.x)
	}
	base_y := arena.ground_y
	if base_y == 0 do base_y = arena.spawns[i].y
	x := clamp(arena.spawns[i].x + (sim.rng_float(&arena.world.rng) * 2 - 1) * 55, min_x + 20, max_x - 20)
	pos := sim.fight_respawn_clear(&arena.polymap, {x, base_y - sim.FIGHT_RESPAWN_ABOVE}, min_x, max_x)
	id := sim.Soldier_Id(i)
	sim.soldier_spawn(&arena.world, arena.resources, id, sim.Respawn{
		target    = id,
		life      = 1,
		team      = sim.fight_team(i),
		primary   = .Punch,
		secondary = .Punch,
		gear      = .Jets,
		pos       = pos,
	})
	sol := &arena.world.soldiers[id]
	sol.remote = false
	sol.vitals.health = SSF3_OFF_START_HEALTH
	sol.vitals.cease_fire = -1
	sol.antics.idle_time = 1000 * 1000
	sol.body.pos = pos
	sol.body.old_pos = pos
	sol.body.velocity = {}
	sol.body.forces = {}
	sol.body.next_push = {}
	facing: i8 = -1 if pos.x > arena.spawns[i].x else 1
	sol.body.direction = facing
	sol.body.old_direction = facing
	sol.controls.aim = {pos.x + f32(facing) * 100, pos.y - 8}
	sim.parachute_attach(&arena.world, arena.resources, id)
}

@(private = "file")
ssf3_off_initial_weapons :: proc(o: ^Ssf3_Offline) {
	arena := &o.arena
	min_x, max_x, top_y := f32(1e9), f32(-1e9), f32(1e9)
	for pos in arena.spawns {
		min_x, max_x = min(min_x, pos.x), max(max_x, pos.x)
		top_y = min(top_y, pos.y)
	}
	base_y := arena.ground_y if arena.ground_y != 0 else top_y
	placed := 0
	for _ in 0 ..< sim.FIGHT_INITIAL_WEAPONS * 6 {
		if placed >= sim.FIGHT_INITIAL_WEAPONS do break
		weapons := sim.FIGHT_SECONDARY_WEAPONS
		weapon := weapons[sim.rng_below(&arena.world.rng, len(weapons))]
		x := min_x + (max_x - min_x) * sim.rng_float(&arena.world.rng)
		start := utils.Vec2{clamp(x, min_x + 20, max_x - 20), base_y - 220}
		id, made := sim.thing_create(&arena.world, arena.resources, .Weapon, start, weapon)
		if !made do continue
		thing := &arena.world.things[id]
		thing.ammo = sim.fight_secondary_ammo(weapon, arena.resources)
		angle := (sim.rng_float(&arena.world.rng) * 2 - 1) * math.PI
		spin := (sim.rng_float(&arena.world.rng) * 2 - 1) * 0.17
		drift := (sim.rng_float(&arena.world.rng) * 2 - 1) * 1.4
		sim.thing_tumble(thing, start, angle, spin, drift, 0)
		for _ in 0 ..< 240 {
			sim.thing_update(&arena.world, arena.resources, id, &arena.authority, &arena.output)
			if arena.world.things[id].kind == .None do break
			if arena.world.things[id].resting do break
		}
		if arena.world.things[id].kind == .None do continue
		thing = &arena.world.things[id]
		thing.timeout = sim.FIGHT_WEAPON_LIFETIME_TICKS
		thing.interest = sim.FIGHT_WEAPON_PICKUP_RESIST_TICKS
		placed += 1
	}
	arena.output = {}
}

@(private = "file")
ssf3_off_arena_open_drop :: proc(o: ^Ssf3_Offline) {
	ssf3_off_initial_weapons(o)
	for i in 0 ..< SSF3_OFF_FIGHTERS {
		if !o.fighters[i].active do continue
		ssf3_off_initial_fighter(o, i)
		ssf3_off_arena_mirror(o, i)
	}
}

@(private = "file")
ssf3_off_arena_reset :: proc(o: ^Ssf3_Offline) {
	if !ssf3_off_arena_ensure(o) do return
	arena := &o.arena
	sim.world_init(&arena.world, &arena.polymap, sim.DEFAULT_GAME_SETTINGS.gravity, seed = 0x53534633)
	arena.world.rules = ssf3_off_rules()
	arena.authority = {}
	arena.output = {}
	arena.ground_y = 0
	for i in 0 ..< SSF3_OFF_FIGHTERS {
		if o.fighters[i].active {
			ssf3_off_arena_reset_fighter(o, i)
			if i == 0 do arena.ground_y = arena.world.soldiers[0].body.pos.y
		} else {
			arena.world.soldiers[sim.Soldier_Id(i)].active = false
		}
	}
}

@(private = "file")
ssf3_off_arena_mirror :: proc(o: ^Ssf3_Offline, i: int) {
	arena := &o.arena
	if !arena.ready do return
	f := &o.fighters[i]
	sol := &arena.world.soldiers[sim.Soldier_Id(i)]
	if !sol.active do return
	f.x = sol.body.pos.x
	f.y = sol.body.pos.y
	f.vx = sol.body.velocity.x
	f.vy = sol.body.velocity.y
	f.grounded = sol.body.on_ground
	f.facing_left = sol.body.direction < 0
	f.jetting = (.Jet in sol.controls.buttons) && sol.body.jet_fuel > 0 && !sol.vitals.dead && !sim.glide_roll_active(sol)
	f.crouching = sol.controls.stance == .Crouch
	f.health = 0 if sol.vitals.dead else i32(clamp(sol.vitals.health, 0, 100))
	f.weapon = sol.arsenal.primary.weapon
	f.ammo = u16(clamp(sol.arsenal.primary.ammo, 0, 65535))
	aim := sol.controls.aim - sol.body.pos
	if utils.length(aim) > 0.001 {
		aim = utils.normalize(aim)
		f.aim_x, f.aim_y = aim.x, aim.y
	}
	max_fuel := f32(max(sim.jet_cap(&arena.world), 1))
	f.fuel = u8(clamp(i32(f32(sol.body.jet_fuel) * 100 / max_fuel + 0.5), 0, 100))
	f.legs = u8(sol.pose.legs.id)
	f.legs_frame = u8(clamp(sol.pose.legs.frame, 1, 255))
	f.body_anim = u8(sol.pose.body.id)
	f.body_frame = u8(clamp(sol.pose.body.frame, 1, 255))
	f.state = ssf3_off_arena_state(sol, sol.body.on_ground)
	f.parachute = sol.carrying.held != nil
}

@(private = "file")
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

@(private = "file")
ssf3_off_move_buttons :: proc(input: net.Msg_SSF3_Input, new_prone, new_change, new_reload: bool) -> sim.Buttons {
	buttons: sim.Buttons
	if (input.dir & net.SSF3_INPUT_LEFT) != 0 do buttons += {.Left}
	if (input.dir & net.SSF3_INPUT_RIGHT) != 0 do buttons += {.Right}
	if (input.dir & net.SSF3_INPUT_UP) != 0 do buttons += {.Jump}
	if (input.dir & net.SSF3_INPUT_DOWN) != 0 do buttons += {.Crouch}
	if (input.extra & net.SSF3_INPUT_JET) != 0 do buttons += {.Jet}
	if new_prone do buttons += {.Prone}
	if (input.buttons & (net.SSF3_INPUT_LIGHT | net.SSF3_INPUT_SECONDARY)) != 0 do buttons += {.Fire}
	if (input.buttons & net.SSF3_INPUT_HEAVY) != 0 do buttons += {.Drop}
	if new_reload do buttons += {.Reload}
	if new_change do buttons += {.Change}
	return buttons
}

@(private = "file")
ssf3_off_fighter_values :: proc(o: ^Ssf3_Offline, i: int) {
	f := &o.fighters[i]
	f.health = SSF3_OFF_START_HEALTH
	f.state = .Idle
	f.grounded = false
	f.crouching = false
	f.jetting = false
	f.fuel = 0
	f.legs = 0
	f.legs_frame = 1
	f.body_anim = 0
	f.body_frame = 1
	f.weapon = .Punch
	f.aim_x, f.aim_y = 0, 0
	f.berserk_ticks = 0
	f.predator_ticks = 0
	f.shield_ticks = 0
	f.shield_cd = 0
	f.respawn_ticks = 0
	f.parachute = false
	f.input = {}
	f.prev_input = {}
}

@(private = "file")
ssf3_off_reset_round_state :: proc(o: ^Ssf3_Offline) {
	for i in 0 ..< SSF3_OFF_FIGHTERS {
		f := &o.fighters[i]
		f.active = i <= o.bot_count
		f.slot = u8(i)
		ssf3_off_fighter_values(o, i)
		f.lives = sim.FIGHT_LIVES
		f.kills = 0
		f.points = 0
		f.damage_taken = 0
	}
	o.damage_by = {}
	o.kit_drops = {}
	o.kit_cycle = 0
	o.weapon_drop_timer = sim.FIGHT_WEAPON_DROP_TICKS
	o.kit_drop_timer = sim.FIGHT_KIT_DROP_TICKS
	o.sim_accum = 0
	o.kill_streak = {}
	o.kill_streak_tick = {}
}

@(private = "file")
ssf3_off_spawn_weapon_drop :: proc(o: ^Ssf3_Offline) {
	arena := &o.arena
	if !arena.ready do return
	min_x, max_x, top_y := f32(1e9), f32(-1e9), f32(1e9)
	for pos in arena.spawns {
		min_x = min(min_x, pos.x)
		max_x = max(max_x, pos.x)
		top_y = min(top_y, pos.y)
	}
	x := min_x + (max_x - min_x) * sim.rng_float(&arena.world.rng)
	weapons := sim.FIGHT_SECONDARY_WEAPONS
	weapon := weapons[sim.rng_below(&arena.world.rng, len(weapons))]
	center := utils.Vec2{x, top_y - 520}
	id, made := sim.thing_create(&arena.world, arena.resources, .Weapon, center, weapon)
	if made {
		thing := &arena.world.things[id]
		thing.ammo = sim.fight_secondary_ammo(weapon, arena.resources)
		angle := (sim.rng_float(&arena.world.rng) * 2 - 1) * math.PI
		spin := (sim.rng_float(&arena.world.rng) * 2 - 1) * 0.17
		drift := (sim.rng_float(&arena.world.rng) * 2 - 1) * 1.4
		sim.thing_tumble(thing, center, angle, spin, drift, 0)
	}
}

@(private = "file")
ssf3_off_pickup_weapons :: proc(o: ^Ssf3_Offline) {
	arena := &o.arena
	for &thing in arena.world.things {
		if thing.kind != .Weapon do continue
		pos := (thing.points[0] + thing.points[1]) * 0.5
		if thing.interest < sim.FIGHT_WEAPON_PICKUP_RESIST_TICKS do continue
		for i in 0 ..< SSF3_OFF_FIGHTERS {
			f := &o.fighters[i]
			if !f.active do continue
			sol := &arena.world.soldiers[sim.Soldier_Id(i)]
			if !sol.active || sol.vitals.dead do continue
			if utils.length(pos - sol.body.pos) > sim.FIGHT_WEAPON_PICKUP_RADIUS do continue
			fresh := sim.weapon_state(arena.resources, thing.weapon)
			fresh.ammo = thing.ammo
			if sol.arsenal.primary.weapon == .Punch {
				sol.arsenal.primary = fresh
			} else {
				sol.arsenal.secondary = fresh
			}
			ssf3_off_sfx_add(o, .Pickup, fresh.weapon, pos, u8(i))
			sim.thing_kill(&thing)
			break
		}
	}
}

@(private = "file")
ssf3_off_spawn_kit_drop :: proc(o: ^Ssf3_Offline) {
	arena := &o.arena
	slot := -1
	for &d, i in o.kit_drops {
		if !d.active {
			slot = i
			break
		}
	}
	if slot < 0 do return
	min_x, max_x := f32(1e9), f32(-1e9)
	for pos in arena.spawns {
		min_x, max_x = min(min_x, pos.x), max(max_x, pos.x)
	}
	x := min_x + (max_x - min_x) * sim.rng_float(&arena.world.rng)
	o.kit_drops[slot] = {
		active  = true,
		kind    = sim.fight_kit_cycle(o.kit_cycle),
		x       = x,
		y       = arena.ground_y - 420,
		timeout = sim.FIGHT_KIT_DROP_TICKS * 2,
	}
	o.kit_cycle += 1
}

@(private = "file")
ssf3_off_step_kit_drops :: proc(o: ^Ssf3_Offline) {
	arena := &o.arena
	for &drop in o.kit_drops {
		if !drop.active do continue
		if !drop.resting {
			drop.vy += arena.world.gravity
			drop.y += drop.vy
			if drop.y >= arena.ground_y {
				drop.y = arena.ground_y
				drop.vy = 0
				drop.resting = true
			}
		}
		if drop.timeout > 0 do drop.timeout -= 1
		if drop.timeout == 0 {
			drop.active = false
			continue
		}
		for i in 0 ..< SSF3_OFF_FIGHTERS {
			f := &o.fighters[i]
			if !f.active || f.health <= 0 do continue
			sol := &arena.world.soldiers[sim.Soldier_Id(i)]
			if !sol.active || sol.vitals.dead do continue
			if utils.length(utils.Vec2{drop.x, drop.y} - sol.body.pos) > sim.FIGHT_KIT_PICKUP_RADIUS do continue
			switch drop.kind {
			case .Berserk:  f.berserk_ticks = sim.FIGHT_BERSERK_TICKS
			case .Predator: f.predator_ticks = sim.FIGHT_PREDATOR_TICKS
			case .Vest, .None:
			}
			drop.active = false
			ssf3_off_sfx_add(o, .Pickup, .Punch, {drop.x, drop.y}, u8(i))
			break
		}
	}
}

@(private = "file")
ssf3_off_age_weapons :: proc(o: ^Ssf3_Offline) {
	for &thing in o.arena.world.things {
		if thing.kind != .Weapon do continue
		if thing.interest < 1_000_000 do thing.interest += 1
		if thing.weapon == .Knife {
			thing.timeout = sim.FIGHT_KNIFE_LIFETIME_TICKS
		} else if thing.timeout > sim.FIGHT_WEAPON_LIFETIME_TICKS {
			thing.timeout = sim.FIGHT_WEAPON_LIFETIME_TICKS
		}
	}
}

@(private = "file")
ssf3_off_collect_sfx :: proc(o: ^Ssf3_Offline) {
	sabered: [SSF3_OFF_FIGHTERS]bool
	now := o.arena.world.tick
	for ruling in small_array.slice(&o.arena.output.rulings) {
		#partial switch r in ruling {
		case sim.Damage:
			attacker_i, target_i := int(r.attacker), int(r.target)
			if target_i >= 0 && target_i < SSF3_OFF_FIGHTERS && r.amount > 0 && r.health_before > 0 {
				owner := u8(net.SSF3_NO_SLOT)
				if attacker_i >= 0 && attacker_i < SSF3_OFF_FIGHTERS do owner = u8(attacker_i)
				ssf3_off_sfx_add(o, .Blood, r.weapon, r.pos, owner, u8(target_i))
			}
			if attacker_i >= 0 && attacker_i < SSF3_OFF_FIGHTERS && target_i >= 0 &&
			   target_i < SSF3_OFF_FIGHTERS && attacker_i != target_i {
				counted := min(r.amount, r.health_before) if r.amount > 0 && r.health_before > 0 else 0
				if counted > 0 do o.damage_by[target_i][attacker_i] += i32(counted + 0.5)
			}
			if r.weapon == .Lightsaber && r.attacker != r.target &&
			   int(r.attacker) < SSF3_OFF_FIGHTERS && int(r.target) < SSF3_OFF_FIGHTERS {
				sabered[int(r.target)] = true
				ssf3_off_sfx_add(o, .Lightsaber_Hit, .Lightsaber, r.pos, u8(r.attacker))
			}
		case sim.Kill:
			target_i, killer_i := int(r.target), int(r.killer)
			if r.killer == r.target {
				if target_i >= 0 && target_i < SSF3_OFF_FIGHTERS {
					o.fighters[target_i].points -= 1
					best, best_damage := -1, i32(0)
					for a in 0 ..< SSF3_OFF_FIGHTERS {
						if a == target_i do continue
						damage := o.damage_by[target_i][a]
						if damage > best_damage do best_damage, best = damage, a
					}
					if best >= 0 do o.fighters[best].points += 1
					o.damage_by[target_i] = {}
				}
				continue
			}
			if target_i >= 0 && target_i < SSF3_OFF_FIGHTERS do o.damage_by[target_i] = {}
			if killer_i < 0 || killer_i >= SSF3_OFF_FIGHTERS do continue
			o.fighters[killer_i].kills += 1
			o.fighters[killer_i].points += 2
			k := killer_i
			if o.kill_streak[k] > 0 && now - o.kill_streak_tick[k] <= u32(sim.FIGHT_MULTI_WINDOW_TICKS) {
				o.kill_streak[k] += 1
			} else {
				o.kill_streak[k] = 1
			}
			o.kill_streak_tick[k] = now
			ssf3_off_sfx_add(o, .Kill, r.weapon, r.pos, u8(k), u8(r.target))
			switch o.kill_streak[k] {
			case 2:          ssf3_off_sfx_add(o, .Double_Kill, .Punch, r.pos, u8(k))
			case 3:          ssf3_off_sfx_add(o, .Triple_Kill, .Punch, r.pos, u8(k))
			case 4 ..= 255:  ssf3_off_sfx_add(o, .Multi_Kill, .Punch, r.pos, u8(k))
			}
		}
	}
	for event in small_array.slice(&o.arena.output.events) {
		#partial switch e in event {
		case sim.Shot_Fired:
			if e.shot.weapon == .Lightsaber do ssf3_off_sfx_add(o, .Fire, .Lightsaber, e.shot.pos, u8(e.shot.owner))
		case sim.Fired:
			ssf3_off_sfx_add(o, .Fire, e.weapon, e.pos, u8(e.soldier))
		case sim.Blood:
			if o.fighters[e.target].shield_ticks > 0 {
				ssf3_off_sfx_add(o, .Shield, .Punch, e.pos, u8(e.target))
			} else if int(e.target) < SSF3_OFF_FIGHTERS && sabered[int(e.target)] {
				// the lightsaber hit already queued its own Star Wars cue
			} else {
				ssf3_off_sfx_add(o, .Hit, .Punch, e.pos, u8(e.target))
			}
		case sim.Explosion:
			ssf3_off_sfx_add(o, .Explosion, e.weapon, e.pos, u8(e.owner))
		case sim.Wall_Hit:
			ssf3_off_sfx_add(o, .Wall, e.weapon, e.pos)
		case sim.Ricochet:
			if e.deflected do ssf3_off_sfx_add(o, .Deflect, .Shuriken, e.pos)
			else do ssf3_off_sfx_add(o, .Wall, .Punch, e.pos)
		case sim.Grenade_Bounce:
			if e.deflected do ssf3_off_sfx_add(o, .Deflect, .Shuriken, e.pos)
		case sim.Thing_Hit:
			if e.thing == .Weapon do ssf3_off_sfx_add(o, .Wall, .Punch, e.pos)
		case sim.Corpse_Landed:
			ssf3_off_sfx_add(o, .Hit, .Punch, e.pos, u8(e.soldier))
		}
	}
}

ssf3_offline_step :: proc(o: ^Ssf3_Offline) {
	if !o.practice && o.timer > 0 do o.timer -= 1
	if !ssf3_off_arena_ensure(o) do return
	arena := &o.arena
	o.sfx_count = 0
	for i in 1 ..< SSF3_OFF_FIGHTERS {
		if o.fighters[i].active do o.fighters[i].input = ssf3_off_bot_input(o, i)
	}

	if o.weapon_drop_timer > 0 do o.weapon_drop_timer -= 1
	if o.weapon_drop_timer == 0 {
		ssf3_off_spawn_weapon_drop(o)
		o.weapon_drop_timer = sim.FIGHT_WEAPON_DROP_TICKS
	}
	if o.kit_drop_timer > 0 do o.kit_drop_timer -= 1
	if o.kit_drop_timer == 0 {
		ssf3_off_spawn_kit_drop(o)
		o.kit_drop_timer = sim.FIGHT_KIT_DROP_TICKS
	}
	prev_health: [SSF3_OFF_FIGHTERS]i32
	prev_weapon: [SSF3_OFF_FIGHTERS]res.Weapon
	prev_ammo: [SSF3_OFF_FIGHTERS]i32
	for i in 0 ..< SSF3_OFF_FIGHTERS {
		f := &o.fighters[i]
		if f.berserk_ticks > 0 do f.berserk_ticks -= 1
		if f.predator_ticks > 0 do f.predator_ticks -= 1
		if f.shield_ticks > 0 do f.shield_ticks -= 1
		if f.shield_cd > 0 do f.shield_cd -= 1
	}
	// Stock losses wait five seconds before respawning from the sky.
	for i in 0 ..< SSF3_OFF_FIGHTERS {
		f := &o.fighters[i]
		if !f.active || f.respawn_ticks <= 0 do continue
		f.respawn_ticks -= 1
		if f.respawn_ticks == 0 {
			ssf3_off_fighter_values(o, i)
			ssf3_off_respawn_fighter(o, i)
			f.shield_ticks = sim.FIGHT_RESPAWN_SHIELD_TICKS
			f.shield_cd = sim.FIGHT_RESPAWN_SHIELD_TICKS
			ssf3_off_arena_mirror(o, i)
			ssf3_off_sfx_add(o, .Spawn, .Punch, {f.x, f.y}, u8(i))
		}
	}
	ssf3_off_step_kit_drops(o)
	// Fresh Block press: 0.5s up, 2s cooldown (the player's manual shield and the bots').
	for i in 0 ..< SSF3_OFF_FIGHTERS {
		f := &o.fighters[i]
		if !f.active || f.shield_cd > 0 do continue
		if (f.input.buttons & net.SSF3_INPUT_BLOCK) != 0 && (f.prev_input.buttons & net.SSF3_INPUT_BLOCK) == 0 {
			f.shield_ticks = sim.FIGHT_SHIELD_TICKS
			f.shield_cd = sim.FIGHT_SHIELD_COOLDOWN_TICKS
		}
	}

	// Aim: the client's vector for the player, nearest opponent otherwise.
	commands: [sim.MAX_PLAYERS]sim.Command
	for i in 0 ..< SSF3_OFF_FIGHTERS {
		f := &o.fighters[i]
		if !f.active || f.respawn_ticks > 0 do continue
		input := f.input
		ax, ay := input.aim_x, input.aim_y
		if mag := utils.length({ax, ay}); mag > 0.001 {
			ax, ay = ax / mag, ay / mag
		} else if other := ssf3_off_nearest_opponent(o, i); other >= 0 {
			dir: f32 = -1 if o.fighters[other].x < f.x else 1
			ax, ay = dir, -0.08
			scale := utils.length({ax, ay})
			ax, ay = ax / scale, ay / scale
		} else {
			ax, ay = -1 if f.facing_left else 1, -0.08
		}
		f.aim_x, f.aim_y = ax, ay
		f.facing_left = ax < 0
		new_prone := (input.extra & net.SSF3_INPUT_PRONE) != 0 && (f.prev_input.extra & net.SSF3_INPUT_PRONE) == 0
		new_change := (input.extra & net.SSF3_INPUT_CHANGE) != 0 && (f.prev_input.extra & net.SSF3_INPUT_CHANGE) == 0
		new_reload := (input.extra & net.SSF3_INPUT_RELOAD) != 0 && (f.prev_input.extra & net.SSF3_INPUT_RELOAD) == 0
		buttons := ssf3_off_move_buttons(input, new_prone, new_change, new_reload)
		sol := &arena.world.soldiers[sim.Soldier_Id(i)]
		commands[sim.Soldier_Id(i)] = sim.Command{
			buttons = buttons,
			aim = {sol.body.pos.x + ax * 120, sol.body.pos.y + ay * 120},
			sequence = arena.world.tick,
		}
		prev_weapon[i] = sol.arsenal.primary.weapon
		prev_ammo[i] = sol.arsenal.primary.ammo
	}
	for i in 0 ..< SSF3_OFF_FIGHTERS {
		f := &o.fighters[i]
		arena.world.rules.damage_dealt[i] = 4.0 if f.berserk_ticks > 0 else 1.0
		arena.world.rules.damage_taken[i] = 1.0
		arena.world.rules.shield[i] = f.shield_ticks > 0
		prev_health[i] = f.health
	}
	o.sim_accum += sim.FIGHT_SIM_SPEED_NUM
	steps := o.sim_accum / sim.FIGHT_SIM_SPEED_DEN
	o.sim_accum %= sim.FIGHT_SIM_SPEED_DEN
	for _ in 0 ..< steps {
		ssf3_off_pickup_weapons(o)
		sim.world_step(&arena.world, arena.resources, &commands, &arena.output, &arena.authority)
		ssf3_off_collect_sfx(o)
		ssf3_off_age_weapons(o)
	}
	for i in 0 ..< SSF3_OFF_FIGHTERS {
		f := &o.fighters[i]
		sol := &arena.world.soldiers[sim.Soldier_Id(i)]
		if prev_ammo[i] > 0 && sol.arsenal.primary.weapon == prev_weapon[i] && sol.arsenal.primary.ammo == 0 &&
		   prev_weapon[i] != .Knife && prev_weapon[i] != .Lightsaber && prev_weapon[i] != .Punch {
			sol.arsenal.primary = sim.weapon_state(arena.resources, .Punch)
		}
		ssf3_off_arena_mirror(o, i)
		if f.health < prev_health[i] && prev_health[i] > 0 do f.damage_taken += prev_health[i] - f.health
		f.prev_input = f.input
	}

	// Practice is endless: each death costs a stock, then waits five seconds and
	// respawns from the sky with a parachute and 5s shield; out of stocks starts a fresh three.
	for i in 0 ..< SSF3_OFF_FIGHTERS {
		f := &o.fighters[i]
		if !f.active || f.health > 0 || f.respawn_ticks > 0 do continue
		if f.lives > 0 do f.lives -= 1
		sol := &arena.world.soldiers[sim.Soldier_Id(i)]
		health := sol.vitals.health
		part := sol.vitals.death.part
		if (part == 12 || (part >= 1 && part <= 4)) && health > sim.HEADCHOP_DEATH_HEALTH do health = sim.HEADCHOP_DEATH_HEALTH
		f.death_health = i32(clamp(health, -32000, 0))
		f.death_part = part
		f.death_vx = sol.vitals.death.velocity.x
		f.death_vy = sol.vitals.death.velocity.y
		ssf3_off_sfx_add(o, .Death, .Punch, {f.x, f.y}, u8(i))
		if f.lives == 0 {
			f.lives = sim.FIGHT_LIVES
			f.damage_taken = 0
		}
		f.respawn_ticks = sim.FIGHT_RESPAWN_TICKS
		f.health = 0
		f.state = .KO
		f.shield_ticks = 0
		f.shield_cd = 0
		f.input = {}
		f.prev_input = {}
		if arena.ready do arena.world.soldiers[sim.Soldier_Id(i)].active = false
	}
}

@(private = "file")
ssf3_offline_state_of :: proc(o: ^Ssf3_Offline) -> net.Msg_SSF3_State {
	m: net.Msg_SSF3_State
	m.active = o.active
	m.phase = o.phase
	m.practice = true
	m.map_name = o.map_name
	m.round = 1
	m.queue_count = 0
	m.champion = o.champion
	m.challenger = o.challenger
	m.winner_slot = net.SSF3_NO_SLOT
	active := 1 + clamp(o.bot_count, 0, 3)
	m.roster_count = u8(active)
	m.roster[0] = o.champion
	m.roster[0].slot = 0
	for i in 1 ..< active {
		m.roster[i] = {slot = u8(i), fighter = .Ryu}
		utils.short_string_set(&m.roster[i].name, SSF3_OFF_BOT_NAMES[i - 1])
	}
	return m
}

ssf3_offline_frame_of :: proc(o: ^Ssf3_Offline) -> net.Msg_SSF3_Frame {
	m: net.Msg_SSF3_Frame
	m.phase = o.phase
	m.round = 1
	m.timer_ticks = o.timer
	for i in 0 ..< SSF3_OFF_FIGHTERS {
		f := &o.fighters[i]
		e := &m.fighters[i]
		e.active = f.active
		e.slot = f.slot
		e.lives = f.lives
		e.points = f.points
		e.shield = f.shield_ticks > 0
		e.parachute = f.parachute
		e.character = o.champion.fighter if i == 0 else .Ryu
		e.x = f.x
		e.y = f.y
		e.facing_left = f.facing_left
		e.health = u16(clamp(f.health, 0, 65535))
		e.state = f.state
		e.attack = .None
		e.jetting = f.jetting
		e.fuel = f.fuel
		e.legs = f.legs
		e.legs_frame = f.legs_frame
		e.body = f.body_anim
		e.body_frame = f.body_frame
		e.weapon = f.weapon
		e.ammo = f.ammo
		if f.berserk_ticks > 0 do e.kits |= net.SSF3_KIT_BERSERK
		if f.predator_ticks > 0 do e.kits |= net.SSF3_KIT_PREDATOR
		e.aim_x, e.aim_y = f.aim_x, f.aim_y
		e.death_health = f.death_health
		e.death_part = f.death_part
		e.death_vx, e.death_vy = f.death_vx, f.death_vy
	}
	drop_i := 0
	for &thing in o.arena.world.things {
		if thing.kind != .Weapon || drop_i >= net.SSF3_DROPS_MAX do continue
		mid := (thing.points[0] + thing.points[1]) * 0.5
		m.drops[drop_i] = {active = true, weapon = thing.weapon, x = mid.x, y = mid.y, flip = thing.flip, angle = sim.thing_angle(&thing)}
		drop_i += 1
	}
	for &drop, i in o.kit_drops {
		if drop.active do m.kits[i] = {active = true, kind = drop.kind, x = drop.x, y = drop.y}
	}
	bullet_i := 0
	for &bullet in o.arena.world.bullets {
		if !bullet.active || bullet_i >= net.SSF3_BULLETS_MAX do continue
		m.bullets[bullet_i] = {
			active = true, owner = u8(bullet.owner), weapon = bullet.weapon,
			x = bullet.pos.x, y = bullet.pos.y, vx = bullet.velocity.x, vy = bullet.velocity.y,
			timeout = u16(clamp(bullet.timeout, 0, 65535)), stuck = bullet.stuck,
		}
		bullet_i += 1
	}
	m.sfx_serial = o.sfx_serial
	o.sfx_serial += 1
	m.sfx_count = u8(clamp(o.sfx_count, 0, net.SSF3_SFX_MAX))
	for i in 0 ..< int(m.sfx_count) do m.sfx[i] = o.sfx[i]
	return m
}

ssf3_offline_start :: proc(o: ^Ssf3_Offline, resources: ^sim.Resources, player_name: string, fighter: net.SSF3_Fighter, bots := 1) -> bool {
	if resources == nil || resources.animations == nil do return false
	o.resources = resources
	rng := sim.Rng{state = u64(time.now()._nsec) | 1}
	idx := sim.fight_map_pick(&rng)
	utils.short_string_set(&o.map_name, sim.FIGHT_MAPS[idx].name)
	if !ssf3_off_arena_ensure(o) do return false
	chosen := fighter
	if int(chosen) >= net.SSF3_FIGHTER_COUNT do chosen = .Ryu
	o.bot_count = clamp(bots, 0, 3)
	o.active = true
	o.practice = true
	o.phase = .Fighting
	o.round = 1
	o.timer = u16(SSF3_OFF_ROUND_SECONDS * sim.TICK_RATE)
	o.champion = {slot = 0, fighter = chosen}
	utils.short_string_set(&o.champion.name, player_name)
	o.challenger = {slot = 1, fighter = .Ryu}
	utils.short_string_set(&o.challenger.name, SSF3_OFF_BOT_NAMES[0])
	o.selected = chosen
	ssf3_off_reset_round_state(o)
	ssf3_off_arena_reset(o)
	ssf3_off_arena_open_drop(o)
	for i in 0 ..< SSF3_OFF_FIGHTERS do ssf3_off_arena_mirror(o, i)
	o.state = ssf3_offline_state_of(o)
	o.frame = ssf3_offline_frame_of(o)
	o.frame_known = true
	o.input = {}
	return true
}

ssf3_offline_destroy :: proc(o: ^Ssf3_Offline) {
	if o.arena.ready do res.map_destroy(&o.arena.polymap)
	o^ = {}
}

@(private = "file")
ssf3_off_nearest_opponent :: proc(o: ^Ssf3_Offline, i: int) -> int {
	best, best_d := -1, f32(1e30)
	for j in 0 ..< SSF3_OFF_FIGHTERS {
		if j == i || !o.fighters[j].active || o.fighters[j].health <= 0 || o.fighters[j].predator_ticks > 0 do continue
		dx, dy := o.fighters[j].x - o.fighters[i].x, (o.fighters[j].y - 18) - o.fighters[i].y
		d := dx * dx + dy * dy
		if d < best_d {
			best, best_d = j, d
		}
	}
	return best
}

// A simple bot: face and strafe around the nearest living opponent, jump/jet toward it,
// aim at its torso, fire when in range, reload/crouch with the LAW and put the shield up
// when someone is close.
@(private = "file")
ssf3_off_bot_input :: proc(o: ^Ssf3_Offline, i: int) -> net.Msg_SSF3_Input {
	f := &o.fighters[i]
	input: net.Msg_SSF3_Input
	target := ssf3_off_nearest_opponent(o, i)
	if target < 0 do return input
	tf := &o.fighters[target]
	tick := o.arena.world.tick + u32(i) * 37
	dx, dy := tf.x - f.x, (tf.y - 18) - f.y
	distance2 := dx * dx + dy * dy
	input.aim_x, input.aim_y = dx, dy

	if distance2 > 80 * 80 {
		if dx < -8 do input.dir |= net.SSF3_INPUT_LEFT
		else if dx > 8 do input.dir |= net.SSF3_INPUT_RIGHT
		if tick % 170 == 0 do input.dir |= net.SSF3_INPUT_UP
	} else {
		// circle an opponent in reach
		if (tick / 40) % 2 == 0 {
			if dx < 0 {
				input.dir |= net.SSF3_INPUT_RIGHT
			} else {
				input.dir |= net.SSF3_INPUT_LEFT
			}
		} else {
			if dx < 0 {
				input.dir |= net.SSF3_INPUT_LEFT
			} else {
				input.dir |= net.SSF3_INPUT_RIGHT
			}
		}
		if tick % 110 == 0 do input.dir |= net.SSF3_INPUT_UP
	}
	if (tf.y < f.y - 30 || f.vy > 1.5) && tick % 80 < 30 do input.extra |= net.SSF3_INPUT_JET

	// Arms: switch to a gun waiting in the second slot, fight with what is in hand.
	if f.weapon == .Punch {
		sol := &o.arena.world.soldiers[sim.Soldier_Id(i)]
		if sol.arsenal.secondary.weapon != .Punch && tick % 36 == 0 &&
		   (f.prev_input.extra & net.SSF3_INPUT_CHANGE) == 0 {
			input.extra |= net.SSF3_INPUT_CHANGE
		}
	}
	#partial switch f.weapon {
	case .LAW:
		input.dir |= net.SSF3_INPUT_DOWN
		if f.ammo <= 0 {
			if tick % 36 == 0 && (f.prev_input.extra & net.SSF3_INPUT_RELOAD) == 0 do input.extra |= net.SSF3_INPUT_RELOAD
		} else if distance2 < 500 * 500 {
			input.buttons |= net.SSF3_INPUT_LIGHT
		}
	case .M79, .Barrett:
		if f.ammo <= 0 {
			if tick % 36 == 0 && (f.prev_input.extra & net.SSF3_INPUT_RELOAD) == 0 do input.extra |= net.SSF3_INPUT_RELOAD
		} else if distance2 < 500 * 500 {
			input.buttons |= net.SSF3_INPUT_LIGHT
		}
	case .Punch, .Knife:
		if distance2 < 160 * 160 do input.buttons |= net.SSF3_INPUT_LIGHT
	case .Thrown_Knife:
	case .USSOCOM, .Desert_Eagles, .AK74, .Ruger77, .Spas12, .Chainsaw, .Shuriken:
		if distance2 < 500 * 500 do input.buttons |= net.SSF3_INPUT_LIGHT
	}
	if distance2 < 130 * 130 && f.shield_cd <= 0 && (f.prev_input.buttons & net.SSF3_INPUT_BLOCK) == 0 {
		input.buttons |= net.SSF3_INPUT_BLOCK
	}
	return input
}

// One offline training tick: read the SSF3 keys, step the local practice simulation, and
// publish the frame/state the shared overlay draws.
ssf3_offline_tick :: proc(match: ^Match) {
	o := &match.ssf3_offline
	if !o.active do return
	input: net.Msg_SSF3_Input
	if !match.in_settings && .Escape not_in match.hud.menus.open && !prompt_up(match) && !match.input.clicked {
		dir, buttons, extra, aim_x, aim_y := ssf3_read_keys(match)
		input = {dir = dir, buttons = buttons, extra = extra, aim_x = aim_x, aim_y = aim_y}
	}
	o.fighters[0].input = input
	ssf3_offline_step(o)
	o.frame = ssf3_offline_frame_of(o)
	o.frame_known = true
	o.state = ssf3_offline_state_of(o)
}
