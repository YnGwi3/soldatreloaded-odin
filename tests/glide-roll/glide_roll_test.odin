package glide_roll_test

import "core:testing"
import sa "core:container/small_array"

import sim "../../core/game"
import res "../../core/resources"
import "../../core/utils"

FLOOR_Y :: f32(0)
AIR_Y :: f32(-500)
START_X :: f32(500)
EPS :: f32(0.001)

// A flat, enclosed test arena with the real animations and game resources.
make_arena :: proc() -> ^sim.Game {
	g := new(sim.Game)
	settings := sim.DEFAULT_GAME_SETTINGS
	settings.downroll = true // this suite tests the move itself; the dedicated test toggles sv_downroll
	if !sim.game_init(g, settings, authority = true) do panic("cannot load the game resources")
	g.polymap = res.map_flat_make(2000, 1200, FLOOR_Y, 100)
	sim.world_init(&g.world, &g.polymap, settings.gravity, seed = 1)
	g.round = sim.round_init(&g.settings)
	g.world.rules = sim.round_rules(&g.round, &g.settings)
	return g
}

spawn_soldier :: proc(g: ^sim.Game, pos: utils.Vec2, facing: i8, velocity := utils.Vec2{}) -> ^sim.Soldier {
	sim.apply_ruling(&g.world, &g.resources, sim.Respawn {
		target = 0, team = .Alpha, primary = .AK74, secondary = .USSOCOM, gear = .Jets, pos = pos,
	})
	sa.clear(&g.world.things_asked) // no flags or parachutes in this arena
	s := &g.world.soldiers[0]
	s.body.velocity = velocity
	s.body.direction = facing
	s.body.old_direction = facing
	s.body.on_ground = false
	s.body.on_ground_last = false
	s.body.on_ground_permanent = false
	s.controls.aim = {pos.x + f32(facing) * 100, pos.y - 8}
	return s
}

// One tick with the facing kept toward `facing`.
tick :: proc(g: ^sim.Game, s: ^sim.Soldier, facing: i8, buttons: sim.Buttons) {
	commands: [sim.MAX_PLAYERS]sim.Command
	commands[0] = {
		sequence = g.world.tick + 1,
		buttons  = buttons,
		aim      = {s.body.pos.x + f32(facing) * 100, s.body.pos.y - 8},
	}
	sim.game_tick(g, &commands)
}

@(test)
forward_glide_roll_cuts_momentum_and_is_spent_until_landing :: proc(t: ^testing.T) {
	g := make_arena()
	defer {
		sim.game_destroy(g)
		free(g)
	}
	s := spawn_soldier(g, {START_X, AIR_Y}, 1, {8, -2}) // fast to the right and rising
	combo: sim.Buttons = {.Right, .Crouch, .Jet}

	tick(g, s, 1, combo)
	testing.expect(t, sim.glide_roll_active(s), "the airborne Crouch + Right + Jet starts a glide roll")
	testing.expect_value(t, s.pose.legs.id, res.Animation_Id.Roll)
	testing.expect_value(t, s.pose.body.id, res.Animation_Id.Roll)
	testing.expect(t, s.controls.glide_roll_used && s.controls.glide_roll_dir == 1, "the glide roll is spent and rolls right")
	testing.expectf(t, abs(s.body.velocity.x - sim.GLIDE_ROLL_SPEED) <= EPS, "old sideways momentum is cut to the glide speed, got %v", s.body.velocity.x)
	testing.expectf(t, abs(s.body.velocity.y - sim.GLIDE_ROLL_START_FALL) <= EPS, "the rise is cut to the slow fall, got %v", s.body.velocity.y)

	fuel := s.body.jet_fuel
	x_after_trigger := s.body.pos.x
	for _ in 0 ..< 10 {
		tick(g, s, 1, combo)
		testing.expect(t, sim.glide_roll_active(s), "the glide keeps rolling while the jet is held")
		testing.expectf(t, abs(s.body.velocity.x - sim.GLIDE_ROLL_SPEED) <= EPS, "the sideways speed stays low, got %v", s.body.velocity.x)
		testing.expectf(t, s.body.velocity.y > 0 && s.body.velocity.y <= sim.GLIDE_ROLL_MAX_FALL + EPS, "the fall stays positive and capped, got %v", s.body.velocity.y)
		testing.expect_value(t, s.body.jet_fuel, fuel) // no jet fuel is burnt by the glide
	}
	testing.expectf(t, s.body.pos.x > x_after_trigger + 9.0 && s.body.pos.x < x_after_trigger + 11.0,
		"ten glide ticks cover about ten glide speeds, moved %v", s.body.pos.x - x_after_trigger)

	// Hold the combo all the way through the roll: when the animation ends the soldier
	// falls normally, and the held jet cannot start a second glide roll in this airtime.
	for _ in 0 ..< 80 {
		if !sim.glide_roll_active(s) do break
		tick(g, s, 1, combo)
	}
	testing.expect(t, !sim.glide_roll_active(s) && !s.body.on_ground, "the roll finishes while still airborne")
	testing.expect(t, s.controls.glide_roll_used && s.controls.glide_roll_dir == 0, "the glide is over and still spent")
	testing.expect_value(t, s.pose.legs.id, res.Animation_Id.Fall)
	testing.expect_value(t, s.pose.body.id, res.Animation_Id.Stand)

	tick(g, s, 1, combo)
	testing.expect(t, !sim.glide_roll_active(s) && s.controls.glide_roll_dir == 0, "the held combo does not glide again in the same air")
	tick(g, s, 1, {.Left, .Crouch, .Jet})
	testing.expect(t, !sim.glide_roll_active(s) && s.controls.glide_roll_dir == 0, "a fresh combo mid-air does not glide again either")
	testing.expect(t, s.pose.legs.id != .Roll && s.pose.legs.id != .Roll_Back, "no second roll animation plays")

	// Land: the next tick gives the glide roll back.
	for _ in 0 ..< 600 {
		tick(g, s, 1, {})
		if s.body.on_ground do break
	}
	testing.expect(t, s.body.on_ground, "the soldier lands")
	tick(g, s, 1, {})
	testing.expect(t, !s.controls.glide_roll_used && s.controls.glide_roll_dir == 0, "touching the ground resets the glide roll")

	// A new airtime (a real jump) can glide again.
	jumped := false
	for _ in 0 ..< 30 {
		tick(g, s, 1, {.Jump})
		if !s.body.on_ground && s.body.pos.y < FLOOR_Y - 20 do jumped = true
		if jumped do break
	}
	testing.expect(t, jumped, "the soldier jumps off the ground")
	tick(g, s, 1, {.Left, .Crouch, .Jet})
	testing.expect(t, sim.glide_roll_active(s), "the next airtime's glide roll is available again")
	testing.expect_value(t, s.pose.legs.id, res.Animation_Id.Roll_Back)
	testing.expect(t, s.controls.glide_roll_dir == -1, "Left rolls backward while facing right")
}

@(test)
backward_glide_roll_cuts_forward_momentum :: proc(t: ^testing.T) {
	g := make_arena()
	defer {
		sim.game_destroy(g)
		free(g)
	}
	s := spawn_soldier(g, {START_X, AIR_Y}, 1, {8, -2}) // moving and facing right
	combo: sim.Buttons = {.Left, .Crouch, .Jet}

	tick(g, s, 1, combo)
	testing.expect(t, sim.glide_roll_active(s), "Crouch + Left + Jet in the air starts a backward glide roll")
	testing.expect_value(t, s.pose.legs.id, res.Animation_Id.Roll_Back)
	testing.expect_value(t, s.pose.body.id, res.Animation_Id.Roll_Back)
	testing.expect(t, s.controls.glide_roll_dir == -1, "the glide is locked to the left")
	testing.expectf(t, abs(s.body.velocity.x + sim.GLIDE_ROLL_SPEED) <= EPS, "the fast rightward momentum is cut to a slow leftward glide, got %v", s.body.velocity.x)
	testing.expectf(t, abs(s.body.velocity.y - sim.GLIDE_ROLL_START_FALL) <= EPS, "the rise is cut to the slow fall, got %v", s.body.velocity.y)

	x_after_trigger := s.body.pos.x
	for _ in 0 ..< 10 do tick(g, s, 1, combo)
	testing.expectf(t, s.body.pos.x < x_after_trigger - 9.0 && s.body.pos.x > x_after_trigger - 11.0,
		"the back roll drifts left at the slow glide speed, moved %v", s.body.pos.x - x_after_trigger)
	testing.expect(t, s.body.velocity.x < 0 && abs(s.body.velocity.x) <= sim.GLIDE_ROLL_SPEED + EPS, "the original rightward speed stays gone")

	// Facing left, holding Left is the forward roll, the direction still relative to facing.
	s = spawn_soldier(g, {START_X, AIR_Y}, -1, {-8, 0})
	tick(g, s, -1, {.Left, .Crouch, .Jet})
	testing.expect(t, sim.glide_roll_active(s), "facing left, Crouch + Left + Jet glides")
	testing.expect_value(t, s.pose.legs.id, res.Animation_Id.Roll)
	testing.expect(t, s.controls.glide_roll_dir == -1, "the forward roll follows the held Left")
	testing.expect(t, s.body.velocity.x < 0 && abs(s.body.velocity.x) <= sim.GLIDE_ROLL_SPEED + EPS, "the leftward momentum is cut to the glide speed")
}

@(test)
glide_roll_needs_air_crouch_direction_and_jet :: proc(t: ^testing.T) {
	g := make_arena()
	defer {
		sim.game_destroy(g)
		free(g)
	}
	s := spawn_soldier(g, {START_X, AIR_Y}, 1)

	// Up in the air, the direction and crouch alone do nothing new.
	for _ in 0 ..< 5 do tick(g, s, 1, {.Right, .Crouch})
	testing.expect(t, !sim.glide_roll_active(s) && !s.controls.glide_roll_used, "no glide without the jet button")
	testing.expect(t, s.pose.legs.id != .Roll && s.pose.legs.id != .Roll_Back, "and no roll animation without the jet")

	// The jet with the direction, but no crouch, is no glide either.
	s = spawn_soldier(g, {START_X, AIR_Y}, 1)
	for _ in 0 ..< 5 do tick(g, s, 1, {.Right, .Jet})
	testing.expect(t, !sim.glide_roll_active(s) && !s.controls.glide_roll_used, "no glide without crouch")
	testing.expect(t, s.pose.legs.id != .Roll && s.pose.legs.id != .Roll_Back, "and no roll animation without crouch")

	// The jet with crouch, but no direction, is no glide either.
	s = spawn_soldier(g, {START_X, AIR_Y}, 1)
	for _ in 0 ..< 5 do tick(g, s, 1, {.Crouch, .Jet})
	testing.expect(t, !sim.glide_roll_active(s) && !s.controls.glide_roll_used, "no glide without a direction")
	testing.expect(t, s.pose.legs.id != .Roll && s.pose.legs.id != .Roll_Back, "and no roll animation without a direction")

	// On the ground, with no fuel to lift off, the combo does not glide either.
	s = spawn_soldier(g, {START_X, FLOOR_Y - 2}, 1)
	tick(g, s, 1, {})
	testing.expect(t, s.body.on_ground, "settled on the floor")
	s.body.jet_fuel = 0
	for _ in 0 ..< 4 do tick(g, s, 1, {.Right, .Crouch, .Jet})
	testing.expect(t, s.body.on_ground, "still on the floor")
	testing.expect(t, !sim.glide_roll_active(s) && !s.controls.glide_roll_used && s.controls.glide_roll_dir == 0, "the glide roll is airborne only")
}

@(test)
glide_roll_obeys_sv_downroll :: proc(t: ^testing.T) {
	g := make_arena()
	defer {
		sim.game_destroy(g)
		free(g)
	}
	combo: sim.Buttons = {.Right, .Crouch, .Jet}

	// sv_downroll off: the combo does nothing new in the air, and the glide is not spent.
	g.settings.downroll = false
	s := spawn_soldier(g, {START_X, AIR_Y}, 1, {8, -2})
	tick(g, s, 1, combo)
	testing.expect(t, !g.world.rules.downroll, "the rule follows the setting")
	testing.expect(t, !sim.glide_roll_active(s) && !s.controls.glide_roll_used && s.controls.glide_roll_dir == 0, "sv_downroll off disables the glide roll")
	testing.expect(t, s.pose.legs.id != .Roll && s.pose.legs.id != .Roll_Back, "no roll animation with sv_downroll off")

	// sv_downroll on: the same trigger glides.
	g.settings.downroll = true
	s = spawn_soldier(g, {START_X, AIR_Y}, 1, {8, -2})
	tick(g, s, 1, combo)
	testing.expect(t, g.world.rules.downroll, "the rule follows the setting")
	testing.expect(t, sim.glide_roll_active(s) && s.controls.glide_roll_dir == 1, "sv_downroll on enables the glide roll")
	testing.expect_value(t, s.pose.legs.id, res.Animation_Id.Roll)
}
