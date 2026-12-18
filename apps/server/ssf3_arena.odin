package server

import "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"

// The SSF3 arena runs on the real Soldat simulation: a small flat poly-map, two core
// game soldiers (unarmed, jets) stepped by game.soldier_update, and the same gravity,
// run/jump/crouch/roll/prone/jet state machines the rest of the game uses. SSF3's own
// layer only reads the resulting positions and animation state and adds melee/projectile
// hit detection, health, rounds and powers on top.

SSF3_ARENA_WIDTH :: f32(2000)
SSF3_ARENA_HEIGHT :: f32(800) // the ceiling, in core world units above the floor
SSF3_ARENA_JET_FUEL :: i32(0) // no fuel: the jet button only triggers the movement moves
SSF3_MOTION_SCALE :: f32(2.0) // horizontal movement forces (2x Soldat)
SSF3_GRAVITY_SCALE :: f32(6)  // heavier gravity for quicker falls
SSF3_JUMP_SCALE :: f32(2.88675) // jump force tuned with the gravity for diagonal jumps
SSF3_SIDE_JUMP_SCALE :: f32(4) // side jumps get 4x vertical force to jump further sideways
SSF3_FLOOR_Y :: f32(0)
SSF3_BODY_FEET_OFFSET :: f32(2) // the feet collision points sit 2 units below body.pos

SSF3_Arena :: struct {
	polymap:   res.Poly_Map,
	world:     game.World,
	ready:     bool,
	resources: ^game.Resources,
}

// The core physics world is built once per server, the first time SSF3 needs it.
ssf3_arena_ensure :: proc(sv: ^Server) -> bool {
	arena := &sv.ssf3_arena
	if arena.ready && arena.resources != nil && arena.resources.animations != nil do return true
	if sv.game == nil || sv.game.resources.animations == nil do return false
	if !arena.ready {
		arena.polymap = res.map_flat_make(SSF3_ARENA_WIDTH, SSF3_ARENA_HEIGHT, SSF3_FLOOR_Y, SSF3_ARENA_JET_FUEL)
		gravity := (sv.settings.gravity if sv.settings.gravity > 0.05 else game.DEFAULT_GAME_SETTINGS.gravity) * SSF3_GRAVITY_SCALE
		game.world_init(&arena.world, &arena.polymap, gravity, seed = 0x53534633)
		arena.world.motion_scale = SSF3_MOTION_SCALE
		arena.world.jump_scale = SSF3_JUMP_SCALE
		arena.world.side_jump_scale = SSF3_SIDE_JUMP_SCALE
		arena.world.rules = {
			max_grenades = 0,
			rope         = false,
		}
		arena.ready = true
	}
	arena.resources = &sv.game.resources
	return true
}

ssf3_arena_destroy :: proc(sv: ^Server) {
	arena := &sv.ssf3_arena
	if arena.ready {
		res.map_destroy(&arena.polymap)
	}
	arena^ = {}
}

ssf3_core_height :: proc(sol: ^game.Soldier) -> f32 {
	return max(0, SSF3_FLOOR_Y - (sol.body.pos.y + SSF3_BODY_FEET_OFFSET))
}

// Put fighter `i` back on its starting side: a fresh core soldier with zero jet fuel
// (the jet is a movement trigger only), alive, unarmed and remote (so its update never
// fires or plays weapon animations).
ssf3_arena_reset_fighter :: proc(sv: ^Server, i: int, x: f32, facing_left: bool) {
	if !ssf3_arena_ensure(sv) do return
	arena := &sv.ssf3_arena
	id := game.Soldier_Id(i)
	pos := utils.Vec2{x, SSF3_FLOOR_Y - SSF3_BODY_FEET_OFFSET}
	game.soldier_spawn(&arena.world, arena.resources, id, game.Respawn{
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

ssf3_arena_reset :: proc(sv: ^Server) {
	if !ssf3_arena_ensure(sv) do return
	sv.ssf3_arena.world.tick = 0
	ssf3_arena_reset_fighter(sv, 0, SSF3_START_X_0, false)
	ssf3_arena_reset_fighter(sv, 1, SSF3_START_X_1, true)
}

// Cancel whatever core locomotion is playing (roll, prone, get-up) so an SSF3 attack or
// hit can take over while keeping the soldier's position and vertical motion.
ssf3_arena_cancel_action :: proc(sv: ^Server, i: int) {
	arena := &sv.ssf3_arena
	if !arena.ready do return
	sol := &arena.world.soldiers[game.Soldier_Id(i)]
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
ssf3_arena_sync_to_core :: proc(sv: ^Server, i: int) {
	arena := &sv.ssf3_arena
	if !arena.ready do return
	f := &sv.gather.ssf3.fighters[i]
	sol := &arena.world.soldiers[game.Soldier_Id(i)]
	if !sol.active do return
	if abs(f.x - sol.body.pos.x) > 0.001 {
		sol.body.pos.x = f.x
		sol.body.old_pos.x = f.x
	}
	h := ssf3_core_height(sol)
	if abs(f.y - h) > 0.2 {
		sol.body.pos.y = SSF3_FLOOR_Y - SSF3_BODY_FEET_OFFSET - f.y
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
ssf3_arena_step :: proc(sv: ^Server, i: int, buttons: game.Buttons, facing_left: bool) -> (jetting: bool) {
	arena := &sv.ssf3_arena
	if !arena.ready do return false
	sol := &arena.world.soldiers[game.Soldier_Id(i)]
	if !sol.active do return false
	dir: f32 = -1 if facing_left else 1
	// The SSF3 facing (auto-facing or mouse aim) is the aim direction for this tick; set it
	// before the state machine so entering prone records the matching old_direction.
	sol.body.direction = -1 if facing_left else 1
	aim := utils.Vec2{sol.body.pos.x + dir * 100, sol.body.pos.y - 8}
	command := game.Command{buttons = buttons, aim = aim, sequence = sv.ssf3_arena.world.tick}
	fuel_before := sol.body.jet_fuel
	out: game.Tick_Output
	game.soldier_update(&arena.world, arena.resources, game.Soldier_Id(i), command, nil, &out)
	// On the flat floor the core collision can leave the feet a hair above the ground
	// and clear on_ground for a tick; stabilize that so Soldat's own locomotion checks
	// (roll, jump, crouch) see a solid floor. Airborne poses (jump/fall) and a lifted
	// superman are above this tiny threshold and are left alone.
	h := ssf3_core_height(sol)
	legs := sol.pose.legs.id
	airborne_pose := legs == .Jump || legs == .Jump_Side || legs == .Fall
	if !airborne_pose && h < 0.08 {
		sol.body.pos.y = SSF3_FLOOR_Y - SSF3_BODY_FEET_OFFSET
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
ssf3_arena_mirror :: proc(sv: ^Server, i: int, jetting: bool) {
	arena := &sv.ssf3_arena
	if !arena.ready do return
	f := &sv.gather.ssf3.fighters[i]
	sol := &arena.world.soldiers[game.Soldier_Id(i)]
	if !sol.active do return
	f.x = sol.body.pos.x
	h := ssf3_core_height(sol)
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
	ssf3_arena_update_hurtbox(sv, i)
}

// The gostek's hurtbox for this tick, in stage coordinates: the extents of its skeleton
// (feet, legs, hips, torso and head points) plus a little sprite padding. The core
// soldier is stepped first, so jumping raises the box and crouching/rolling/prone lowers
// or flattens it; SSF3 strikes collide with this, not with the old feet-anchored point.
ssf3_arena_update_hurtbox :: proc(sv: ^Server, i: int) {
	arena := &sv.ssf3_arena
	f := &sv.gather.ssf3.fighters[i]
	sol := &arena.world.soldiers[game.Soldier_Id(i)]
	if !sol.active {
		f.hurt_x0, f.hurt_x1 = f.x - 14.0, f.x + 14.0
		f.hurt_y0, f.hurt_y1 = f.y, f.y + 180.0
		return
	}
	joints := game.soldier_pose(arena.resources.animations, sol, sol.body.pos)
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
	f.hurt_x0 = f.x + (min_x - sol.body.pos.x) * SSF3_CORE_X_SCALE - SSF3_HURT_PAD
	f.hurt_x1 = f.x + (max_x - sol.body.pos.x) * SSF3_CORE_X_SCALE + SSF3_HURT_PAD
	f.hurt_y0 = f.y
	f.hurt_y1 = f.y + (max_y - min_y) * SSF3_CORE_Y_SCALE + SSF3_HURT_PAD
}

// Movement state from the core legs animation, used until an SSF3 overlay state (attack,
// hit, block, KO) replaces it.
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
