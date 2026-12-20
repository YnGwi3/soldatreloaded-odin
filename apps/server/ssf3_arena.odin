package server

import "core:log"
import "core:math"

import "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"

// The Super Soldat Mates arena (SSF3 in the code and wire) is a real Soldat map, picked
// at random from game.FIGHT_MAPS for each match, stepped by the core world: up to six
// soldiers on the map's own polygons with stock gravity, a 0.75% jet tank, weapon drops and
// the three Super Soldat Mates kits. No flags, map kits or other things are placed.

SSF3_Arena :: struct {
	polymap:   res.Poly_Map,
	world:     game.World,
	ready:     bool,
	resources: ^game.Resources,
	spawns:    [game.FIGHT_MAX_FIGHTERS]utils.Vec2, // up to six stage starts on this map
	map_name:  net.Map_Name, // the fight map currently loaded
	authority: game.Authority,
	output:    game.Tick_Output,
	ground_y:  f32, // the main stage's surface, for kits falling from the sky
}

@(private = "file")
ssf3_arena_rules :: proc() -> game.Rules {
	return {
		max_grenades = 0,
		rope         = false,
		downroll     = true,
		fight_weapons = true,
		fight_flat_damage = true,
		hitbox_scale = game.FIGHT_GOSTEK_SCALE,
		jet_cap_scale = game.FIGHT_JET_SCALE,
		soldier_gravity_scale = game.FIGHT_SOLDIER_GRAVITY_SCALE,
	}
}

// Load the chosen fight map (another map replaces the old one). False if it can't be
// loaded. An unknown name falls back to the first fight map.
ssf3_arena_load :: proc(sv: ^Server, map_name: string) -> bool {
	arena := &sv.ssf3_arena
	if sv.game == nil || sv.game.resources.animations == nil do return false
	name := map_name
	if name == "" do name = game.FIGHT_MAPS[0].name
	if arena.ready && utils.short_string_text(&arena.map_name) == name {
		arena.resources = &sv.game.resources
		return true
	}
	if arena.ready {
		res.map_destroy(&arena.polymap)
		arena.polymap = {}
		arena.ready = false
	}
	polymap, loaded := res.map_load(game.DATA_DIR, name)
	if !loaded {
		log.errorf("Super Soldat Mates: cannot load the map %s", name)
		arena.map_name = {}
		return false
	}
	res.map_scale(&polymap, game.FIGHT_MAP_SCALE)
	arena.polymap = polymap
	gravity := sv.settings.gravity if sv.settings.gravity > 0.05 else game.DEFAULT_GAME_SETTINGS.gravity
	game.world_init(&arena.world, &arena.polymap, gravity, seed = 0x53534633)
	arena.world.rules = ssf3_arena_rules()
	arena.authority = {}
	arena.output = {}
	if info, known := game.fight_map_by_name(name); known {
		for i in 0 ..< game.FIGHT_MAX_FIGHTERS do arena.spawns[i] = info.starts[i] * game.FIGHT_MAP_SCALE
	} else {
		ssf3_arena_pick_spawns(&arena.polymap, &arena.spawns)
	}
	utils.short_string_set(&arena.map_name, name)
	arena.resources = &sv.game.resources
	arena.ready = true
	return true
}

// Make sure the arena holds the server's currently chosen fight map.
ssf3_arena_ensure :: proc(sv: ^Server) -> bool {
	return ssf3_arena_load(sv, utils.short_string_text(&sv.gather.ssf3.map_name))
}

// First active Alpha and Bravo spawns of a map outside game.FIGHT_MAPS, with any other
// active player spawns as the fallback for a map that lacks one of the teams; the extra
// Super Soldat Mates spots repeat the first two with small offsets.
@(private = "file")
ssf3_arena_pick_spawns :: proc(polymap: ^res.Poly_Map, spawns: ^[game.FIGHT_MAX_FIGHTERS]utils.Vec2) {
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
	if !found[0] do spawns[0] = {-50 * game.FIGHT_MAP_SCALE, 0}
	if !found[1] do spawns[1] = {50 * game.FIGHT_MAP_SCALE, 0}
	for i in 2 ..< game.FIGHT_MAX_FIGHTERS {
		spawns[i] = spawns[i % 2] + {f32(i - 1) * 18, 0}
	}
}

ssf3_arena_destroy :: proc(sv: ^Server) {
	arena := &sv.ssf3_arena
	if arena.ready {
		res.map_destroy(&arena.polymap)
	}
	arena^ = {}
}

// Put fighter `i` on its stage start: a fresh core soldier, unarmed, with the limited
// Super Soldat Mates jet tank. It is not remote, so the core weapons work. Its start hovers a
// little above the platform; settle it onto the map's own polygons so waiting and
// countdown screens show it standing.
ssf3_arena_reset_fighter :: proc(sv: ^Server, i: int) {
	if !ssf3_arena_ensure(sv) do return
	arena := &sv.ssf3_arena
	if i < 0 || i >= game.FIGHT_MAX_FIGHTERS do return
	id := game.Soldier_Id(i)
	pos := arena.spawns[i]
	facing: i8 = 1 if i % 2 == 0 else -1
	game.soldier_spawn(&arena.world, arena.resources, id, game.Respawn{
		target    = id,
		life      = 1,
		team      = game.fight_team(i),
		primary   = .Punch,
		secondary = .Punch,
		gear      = .Jets,
		pos       = pos,
	})
	sol := &arena.world.soldiers[id]
	sol.remote = false
	sol.vitals.health = 100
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
	settle: game.Tick_Output
	for _ in 0 ..< 120 {
		game.soldier_update(&arena.world, arena.resources, id, game.Command{aim = sol.controls.aim}, nil, &settle)
		if sol.body.on_ground do break
	}
}

// A stock loss: respawn high over the middle of the stage at a random x, under a
// core parachute. The caller gives the 5s spawn shield; the fighter floats down until
// landing or freeing the canopy with the jet.
ssf3_arena_respawn_fighter :: proc(sv: ^Server, i: int) {
	if !ssf3_arena_ensure(sv) do return
	arena := &sv.ssf3_arena
	if i < 0 || i >= game.FIGHT_MAX_FIGHTERS do return
	id := game.Soldier_Id(i)
	min_x, max_x := arena.spawns[0].x, arena.spawns[0].x
	top_y := arena.spawns[0].y
	for pos in arena.spawns {
		min_x = min(min_x, pos.x)
		max_x = max(max_x, pos.x)
		top_y = min(top_y, pos.y)
	}
	// Respawn near the living fighters (their average place), a short fall above them,
	// so the camera and zoom do not jump across the map when a stock comes back.
	s := &sv.gather.ssf3
	live_x, live_y, live_count := f32(0), f32(0), 0
	for j in 0 ..< game.FIGHT_MAX_FIGHTERS {
		if j == i do continue
		other := &s.fighters[j]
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
	x := clamp(center_x + (game.rng_float(&arena.world.rng) * 2 - 1) * 45, min_x + 20, max_x - 20)
	pos := game.fight_respawn_clear(&arena.polymap, {x, base_y - game.FIGHT_RESPAWN_ABOVE}, min_x, max_x)
	x = pos.x
	center_x = (min_x + max_x) * 0.5
	facing: i8 = -1 if x > center_x else 1
	game.soldier_spawn(&arena.world, arena.resources, id, game.Respawn{
		target    = id,
		life      = 1,
		team      = game.fight_team(i),
		primary   = .Punch,
		secondary = .Punch,
		gear      = .Jets,
		pos       = pos,
	})
	sol := &arena.world.soldiers[id]
	sol.remote = false
	sol.vitals.health = 100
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
	game.parachute_attach(&arena.world, arena.resources, id)
}

// The start of a fight: every active fighter comes down under a parachute a little above
// its own stage start, instead of standing there. Used by the Countdown, so the first
// fall starts when the bell rings.
ssf3_arena_initial_fighter :: proc(sv: ^Server, i: int) {
	if !ssf3_arena_ensure(sv) do return
	arena := &sv.ssf3_arena
	if i < 0 || i >= game.FIGHT_MAX_FIGHTERS do return
	min_x, max_x := arena.spawns[0].x, arena.spawns[0].x
	for pos in arena.spawns {
		min_x = min(min_x, pos.x)
		max_x = max(max_x, pos.x)
	}
	base_y := arena.ground_y
	if base_y == 0 do base_y = arena.spawns[i].y
	x := clamp(arena.spawns[i].x + (game.rng_float(&arena.world.rng) * 2 - 1) * 55, min_x + 20, max_x - 20)
	pos := game.fight_respawn_clear(&arena.polymap, {x, base_y - game.FIGHT_RESPAWN_ABOVE}, min_x, max_x)
	id := game.Soldier_Id(i)
	game.soldier_spawn(&arena.world, arena.resources, id, game.Respawn{
		target    = id,
		life      = 1,
		team      = game.fight_team(i),
		primary   = .Punch,
		secondary = .Punch,
		gear      = .Jets,
		pos       = pos,
	})
	sol := &arena.world.soldiers[id]
	sol.remote = false
	sol.vitals.health = 100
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
	game.parachute_attach(&arena.world, arena.resources, id)
}

// Clear the arena world and spawn every active Super Soldat Mates fighter.
ssf3_arena_reset :: proc(sv: ^Server) {
	if !ssf3_arena_ensure(sv) do return
	arena := &sv.ssf3_arena
	s := &sv.gather.ssf3
	gravity := sv.settings.gravity if sv.settings.gravity > 0.05 else game.DEFAULT_GAME_SETTINGS.gravity
	game.world_init(&arena.world, &arena.polymap, gravity, seed = 0x53534633)
	arena.world.rules = ssf3_arena_rules()
	arena.authority = {}
	arena.output = {}
	arena.ground_y = 0
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		if s.fighters[i].active {
			ssf3_arena_reset_fighter(sv, i)
			if arena.ground_y == 0 do arena.ground_y = arena.world.soldiers[game.Soldier_Id(i)].body.pos.y
		} else {
			arena.world.soldiers[game.Soldier_Id(i)].active = false
		}
	}
}

// Some guns already lie on the floor when a fight starts. They are dropped from just
// above the stage, tumbling under the same physics as the timed drops, and settled before
// the Countdown frame goes out.
@(private = "file")
ssf3_arena_initial_weapons :: proc(sv: ^Server) {
	arena := &sv.ssf3_arena
	if !arena.ready do return
	min_x, max_x, top_y := f32(1e9), f32(-1e9), f32(1e9)
	for pos in arena.spawns {
		min_x, max_x = min(min_x, pos.x), max(max_x, pos.x)
		top_y = min(top_y, pos.y)
	}
	base_y := arena.ground_y if arena.ground_y != 0 else top_y
	placed := 0
	for _ in 0 ..< game.FIGHT_INITIAL_WEAPONS * 6 {
		if placed >= game.FIGHT_INITIAL_WEAPONS do break
		weapons := game.FIGHT_SECONDARY_WEAPONS
		weapon := weapons[game.rng_below(&arena.world.rng, len(weapons))]
		x := min_x + (max_x - min_x) * game.rng_float(&arena.world.rng)
		start := utils.Vec2{clamp(x, min_x + 20, max_x - 20), base_y - 220}
		id, made := game.thing_create(&arena.world, arena.resources, .Weapon, start, weapon)
		if !made do continue
		thing := &arena.world.things[id]
		thing.ammo = game.fight_secondary_ammo(weapon, arena.resources)
		angle := (game.rng_float(&arena.world.rng) * 2 - 1) * math.PI
		spin := (game.rng_float(&arena.world.rng) * 2 - 1) * 0.17
		drift := (game.rng_float(&arena.world.rng) * 2 - 1) * 1.4
		game.thing_tumble(thing, start, angle, spin, drift, 0)
		for _ in 0 ..< 240 {
			game.thing_update(&arena.world, arena.resources, id, &arena.authority, &arena.output)
			if arena.world.things[id].kind == .None do break
			if arena.world.things[id].resting do break
		}
		if arena.world.things[id].kind == .None do continue
		thing = &arena.world.things[id]
		thing.timeout = game.FIGHT_WEAPON_LIFETIME_TICKS
		thing.interest = game.FIGHT_WEAPON_PICKUP_RESIST_TICKS
		placed += 1
	}
	arena.output = {}
}

// The start of a match: guns on the floor and the fighters under parachutes. The
// Countdown holds them in the air for a moment; the bell starts the fall.
ssf3_arena_open_drop :: proc(sv: ^Server) {
	arena := &sv.ssf3_arena
	s := &sv.gather.ssf3
	if !arena.ready do return
	ssf3_arena_initial_weapons(sv)
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		if !s.fighters[i].active do continue
		ssf3_arena_initial_fighter(sv, i)
		ssf3_arena_mirror(sv, i)
	}
}

// Spawn a weapon high over the stage, every 343 ticks (about 5.7 seconds). It falls under the
// core thing physics and is picked up by the manual Super Soldat Mates pickup below.
ssf3_arena_spawn_weapon_drop :: proc(sv: ^Server) -> (weapon: res.Weapon, ok: bool) {
	arena := &sv.ssf3_arena
	if !arena.ready do return
	min_x, max_x, top_y := f32(1e9), f32(-1e9), f32(1e9)
	for pos in arena.spawns {
		min_x = min(min_x, pos.x)
		max_x = max(max_x, pos.x)
		top_y = min(top_y, pos.y)
	}
	x := min_x + (max_x - min_x) * game.rng_float(&arena.world.rng)
	weapons := game.FIGHT_SECONDARY_WEAPONS
	weapon = weapons[game.rng_below(&arena.world.rng, len(weapons))]
	center := utils.Vec2{x, top_y - 520}
	id, made := game.thing_create(&arena.world, arena.resources, .Weapon, center, weapon)
	if !made do return
	thing := &arena.world.things[id]
	thing.ammo = game.fight_secondary_ammo(weapon, arena.resources)
	angle := (game.rng_float(&arena.world.rng) * 2 - 1) * math.PI
	spin := (game.rng_float(&arena.world.rng) * 2 - 1) * 0.17
	drift := (game.rng_float(&arena.world.rng) * 2 - 1) * 1.4
	game.thing_tumble(thing, center, angle, spin, drift, 0)
	return weapon, true
}

// Giving a weapon replaces whatever is in hand; the core's own pickup only takes guns
// when empty-handed, which would keep a fighter from ever swapping to the next drop.
ssf3_arena_pickup_weapons :: proc(sv: ^Server) {
	arena := &sv.ssf3_arena
	s := &sv.gather.ssf3
	for &thing in arena.world.things {
		if thing.kind != .Weapon do continue
		pos := (thing.points[0] + thing.points[1]) * 0.5
		for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
			if !s.fighters[i].active do continue
			if s.practice && s.fighters[i].slot == SSF3_NO_SLOT do continue // Training Dummy
			sol := &arena.world.soldiers[game.Soldier_Id(i)]
			if !sol.active || sol.vitals.dead do continue
			if thing.interest < game.FIGHT_WEAPON_PICKUP_RESIST_TICKS do continue // dropped guns resist a moment
			if utils.length(pos - sol.body.pos) > game.FIGHT_WEAPON_PICKUP_RADIUS do continue
			// A shot into the secondary slot when the hands are full; otherwise in hand.
			// Q (the normal Soldat change key) swaps the two slots.
			fresh := game.weapon_state(arena.resources, thing.weapon)
			fresh.ammo = thing.ammo
			if sol.arsenal.primary.weapon == .Punch {
				sol.arsenal.primary = fresh
			} else {
				sol.arsenal.secondary = fresh
			}
			ssf3_sfx_add(s, .Pickup, fresh.weapon, pos, u8(i))
			game.thing_kill(&thing)
			break
		}
	}
}

// Age Super Soldat Mates weapon things: half a second of pickup resistance, a 10-second lying
// lifetime for used/dropped guns, and knives (melee) left around indefinitely.
ssf3_arena_age_weapons :: proc(sv: ^Server) {
	arena := &sv.ssf3_arena
	for &thing in arena.world.things {
		if thing.kind != .Weapon do continue
		if thing.interest < 1_000_000 do thing.interest += 1
		if thing.weapon == .Knife {
			thing.timeout = game.FIGHT_KNIFE_LIFETIME_TICKS
		} else if thing.timeout > game.FIGHT_WEAPON_LIFETIME_TICKS {
			thing.timeout = game.FIGHT_WEAPON_LIFETIME_TICKS
		}
	}
}

// One full core world step with authority: movement, weapons and their bullets, weapon
// pickups, deadly polygons and damage are all judged by the core. The two (or up to six)
// commands were prepared by the lobby from the wire inputs.
ssf3_arena_world_step :: proc(sv: ^Server, commands: ^[game.MAX_PLAYERS]game.Command) {
	arena := &sv.ssf3_arena
	s := &sv.gather.ssf3
	if !arena.ready do return
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		f := &s.fighters[i]
		arena.world.rules.damage_dealt[i] = 4.0 if f.berserk_ticks > 0 else 1.0
		arena.world.rules.damage_taken[i] = 1.0
		arena.world.rules.shield[i] = f.shield_ticks > 0
	}
	ssf3_arena_pickup_weapons(sv)
	game.world_step(&arena.world, arena.resources, commands, &arena.output, &arena.authority)
	ssf3_arena_age_weapons(sv)
}

// Copy the core soldier's map position, weapon, health and animation state into the
// wire-facing fighter.
ssf3_arena_mirror :: proc(sv: ^Server, i: int) {
	arena := &sv.ssf3_arena
	s := &sv.gather.ssf3
	if !arena.ready do return
	f := &s.fighters[i]
	sol := &arena.world.soldiers[game.Soldier_Id(i)]
	if !sol.active do return
	f.x = sol.body.pos.x
	f.y = sol.body.pos.y
	f.vx = sol.body.velocity.x
	f.vy = sol.body.velocity.y
	f.grounded = sol.body.on_ground
	f.facing_left = sol.body.direction < 0
	f.jetting = (.Jet in sol.controls.buttons) && sol.body.jet_fuel > 0 && !sol.vitals.dead && !game.glide_roll_active(sol)
	f.crouching = sol.controls.stance == .Crouch
	f.health = 0 if sol.vitals.dead else i32(clamp(sol.vitals.health, 0, 100))
	f.weapon = sol.arsenal.primary.weapon
	f.ammo = u16(clamp(sol.arsenal.primary.ammo, 0, 65535))
	aim := sol.controls.aim - sol.body.pos
	if utils.length(aim) > 0.001 {
		aim = utils.normalize(aim)
		f.aim_x, f.aim_y = aim.x, aim.y
	}
	max_fuel := f32(max(game.jet_cap(&arena.world), 1))
	f.fuel = u8(clamp(i32(f32(sol.body.jet_fuel) * 100 / max_fuel + 0.5), 0, 100))
	f.legs = u8(sol.pose.legs.id)
	f.legs_frame = u8(clamp(sol.pose.legs.frame, 1, 255))
	f.body_anim = u8(sol.pose.body.id)
	f.body_frame = u8(clamp(sol.pose.body.frame, 1, 255))
	f.state = ssf3_arena_state(sol, sol.body.on_ground)
	f.parachute = sol.carrying.held != nil
}

// Movement state from the core legs animation.
ssf3_arena_state :: proc(sol: ^game.Soldier, grounded: bool) -> net.SSF3_Fighter_State {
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
